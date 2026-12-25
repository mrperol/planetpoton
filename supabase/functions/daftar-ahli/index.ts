// Planet Poton: daftar ahli, daftar ejen dan buang keahlian
// Dipanggil dari halaman admin dan halaman ejen.
//  - Admin (e-mel dalam jadual public.admins): daftar ahli, daftar ejen, luluskan ahli, buang keahlian,
//    betulkan nama/e-mel/telefon, tukar ahli yang tersalah daftar kepada ejen.
//  - Ejen aktif (dalam jadual public.ejen): daftar ahli sahaja. Ahli itu direkod di bawah ejen.
//    Sistem kredit: jika ejen ada kredit, satu kredit digunakan dan ahli itu terus aktif.
//    Jika tiada kredit, pendaftaran dihantar dan ahli belum boleh log masuk sehingga admin
//    mengesahkannya (selepas bayaran dibuat).
// Akaun baharu log masuk dengan e-mel sebenar pemiliknya, jadi kata laluan boleh ditetapkan semula
// melalui e-mel. Akaun lama (nama pengguna@MEMBER_DOMAIN) masih boleh log masuk seperti biasa.
// Akaun dibuat dengan kunci rahsia di pelayan, jadi kunci itu tidak pernah ada dalam kod permainan.
//
// Cara pasang: Supabase > Edge Functions > daftar-ahli > Code, tampal fail ini, kemudian Deploy.
// Dalam tetapan fungsi, matikan "Verify JWT with legacy secret" (fungsi ini semak sendiri siapa yang memanggil).
// SUPABASE_URL disediakan oleh Supabase secara automatik.
// Kunci rahsia: secret SERVICE_KEY (kunci sb_secret_...), atau SUPABASE_SERVICE_ROLE_KEY yang lama.
// Pilihan: secret MEMBER_DOMAIN (mesti sama dengan CONFIG.MEMBER_DOMAIN dalam index.html); untuk akaun lama.

import { createClient } from "npm:@supabase/supabase-js@2";

// Kunci rahsia: guna secret SERVICE_KEY (kunci sb_secret_...) kalau ada, kalau tak guna kunci service role lama.
const SERVICE_KEY = Deno.env.get("SERVICE_KEY") || Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
let admin: any = null;
const DOMAIN = Deno.env.get("MEMBER_DOMAIN") ?? "ahli.graffitimalaysia.com";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const out = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return out({ error: "Kaedah tidak dibenarkan." }, 405);
  try {
    return await handle(req);
  } catch (e) {
    return out({ error: "Ralat fungsi: " + ((e as Error)?.message ?? String(e)) }, 500);
  }
});

const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/;

// Semak nama, e-mel dan kata laluan. Pulangkan mesej ralat, atau null jika semuanya betul.
function semak(nama: string, email: string, pass: string): string | null {
  if (nama.length < 1 || nama.length > 40) return "Nama mesti antara 1 hingga 40 aksara.";
  if (email.length > 254 || !EMAIL_RE.test(email)) return "Masukkan e-mel yang sah, contohnya nama@gmail.com.";
  if (email.endsWith("@" + DOMAIN)) return "Gunakan e-mel sebenar pemilik akaun.";
  if (pass.length < 8 || pass.length > 72) return "Kata laluan mesti sekurang-kurangnya 8 aksara.";
  return null;
}

const BAN_LAMA = "876000h"; // kira-kira 100 tahun: akaun menunggu kelulusan admin

// Buat akaun log masuk dengan e-mel pemilik (tiada e-mel pengesahan dihantar).
// tunggu = true: akaun disekat sehingga admin meluluskannya.
// Pulangkan { uid, email } atau { res } (respons ralat).
async function buatAkaun(email: string, pass: string, nama: string, jenis: string, tunggu = false) {
  const { data: made, error: mkErr } = await admin.auth.admin.createUser({
    email, password: pass, email_confirm: true, user_metadata: { nama, jenis, tukar_kata_laluan: true }, // tukar kata laluan semasa log masuk pertama
    ...(tunggu ? { ban_duration: BAN_LAMA } : {}),
  });
  if (mkErr || !made?.user) {
    if (/already|registered|exists/i.test(mkErr?.message ?? "")) {
      return { res: out({ error: "E-mel ini sudah digunakan oleh akaun lain." }, 409) };
    }
    return { res: out({ error: "Tidak dapat buat akaun: " + (mkErr?.message ?? "ralat") }, 500) };
  }
  const uid = made.user.id as string;
  if (tunggu && !made.user.banned_until) {
    const { error: bErr } = await admin.auth.admin.updateUserById(uid, { ban_duration: BAN_LAMA });
    if (bErr) {
      await admin.auth.admin.deleteUser(uid);
      return { res: out({ error: "Tidak dapat simpan status menunggu kelulusan: " + bErr.message }, 500) };
    }
  }
  return { uid, email };
}

// Fee pengurusan ejen: null = tiada fee, undefined = tidak sah.
function bacaFee(v: unknown): number | null | undefined {
  if (v === null || v === undefined || v === "") return null;
  const fee = Number(v);
  if (!(Number.isFinite(fee) && fee >= 0 && fee <= 100000)) return undefined;
  return fee ? Math.round(fee * 100) / 100 : null;
}

// Betulkan butiran akaun. a = rekod ahli, ej = rekod ejen (satu atau kedua-duanya boleh tiada:
// ibu bapa yang membeli sendiri hanya ada e-mel).
async function betulkan(b: any, user: any, raw: string, a: any, ej: any): Promise<Response> {
  const uid = user.id as string;
  const lama = raw.toLowerCase();
  const emel = String(b?.email ?? "").trim().toLowerCase() || lama;
  const nama = String(b?.nama ?? "").trim().replace(/\s+/g, " ");
  const tel = String(b?.telefon ?? "").trim().replace(/\s+/g, " ");
  if (tel.length > 20) return out({ error: "Nombor telefon terlalu panjang." }, 400);
  if ((a || ej) && (nama.length < 1 || nama.length > 40)) return out({ error: "Nama mesti antara 1 hingga 40 aksara." }, 400);
  const tukarEmel = emel !== lama;
  if (tukarEmel) {
    if (a?.nama_pengguna || ej?.nama_pengguna) {
      return out({ error: "Akaun ini log masuk dengan nama pengguna, jadi e-melnya tidak boleh ditukar." }, 400);
    }
    if (emel.length > 254 || !EMAIL_RE.test(emel)) return out({ error: "Masukkan e-mel yang sah, contohnya nama@gmail.com." }, 400);
    if (emel.endsWith("@" + DOMAIN)) return out({ error: "Gunakan e-mel sebenar pemilik akaun." }, 400);
    // Akaun log masuk dahulu: jika e-mel baharu sudah digunakan, tiada apa-apa yang berubah.
    const { error: uErr } = await admin.auth.admin.updateUserById(uid, { email: emel, email_confirm: true });
    if (uErr) {
      if (/already|registered|exists/i.test(uErr.message ?? "")) {
        return out({ error: "E-mel ini sudah digunakan oleh akaun lain." }, 409);
      }
      return out({ error: "Tidak dapat tukar e-mel: " + uErr.message }, 500);
    }
  }
  const undur = async (msg: string) => {
    if (tukarEmel) await admin.auth.admin.updateUserById(uid, { email: raw, email_confirm: true });
    return out({ error: "Tidak dapat simpan pembetulan: " + msg }, 500);
  };
  const butiran = { nama, telefon: tel || null };
  if (a) {
    const { error } = await admin.from("ahli").update(butiran).eq("user_id", uid);
    if (error) return await undur(error.message);
  }
  if (ej) {
    const { error } = await admin.from("ejen").update(butiran).eq("user_id", uid);
    if (error) return await undur(error.message);
  }
  let amaran: string | null = null;
  if (tukarEmel) {
    // Akses dan had anak direkod mengikut e-mel, jadi pindahkan sekali. Bagi ahli dan ejen, hanya rekod
    // "AHLI-..." mereka sendiri dipindahkan; bagi ibu bapa yang membeli sendiri, semua pembelian mereka.
    const emails = [...new Set([raw, lama])];
    let q = admin.from("purchases").update({ email: emel }).in("email", emails);
    if (a) q = q.eq("order_number", "AHLI-" + String(a.no_ahli).padStart(4, "0"));
    else if (ej) q = q.like("order_number", "AHLI-%");
    const { error: pErr } = await q;
    const { data: had, error: hErr } = await admin.from("kid_limits").select("max_kids").in("email", emails);
    let kErr = hErr;
    if (!kErr && had?.length) {
      const max = Math.max(...had.map((h: { max_kids: number }) => h.max_kids));
      ({ error: kErr } = await admin.from("kid_limits").upsert({ email: emel, max_kids: max }, { onConflict: "email" }));
      if (!kErr) await admin.from("kid_limits").delete().in("email", emails);
    }
    if (pErr || kErr) amaran = "E-mel sudah ditukar, tetapi rekod pembelian atau had anak tidak dapat dipindahkan. Semak akses akaun ini.";
  }
  if (a || ej) {
    // Salinan nama sahaja (rekod akaun dan sejarah jualan): kegagalan di sini tidak menjejaskan akaun.
    await admin.auth.admin.updateUserById(uid, { user_metadata: { ...(user.user_metadata ?? {}), nama } });
    if (a) await admin.from("jualan_ejen").update({ nama_ahli: nama }).eq("ahli_id", uid);
  }
  return out({
    dibetulkan: true, user_id: uid, nama: a || ej ? nama : null, email: emel, telefon: a || ej ? tel || null : null,
    no_ahli: a?.no_ahli ?? null, no_ejen: ej?.no_ejen ?? null, emel_ditukar: tukarEmel, amaran,
  });
}

// Tukar ahli yang tersalah daftar kepada ejen: rekod ejen dibuat, kemudian rekod ahli dibuang.
// Kredit ejen yang mendaftarkannya (jika ada) tidak dipulangkan di sini; admin melaraskannya sendiri.
async function tukarEjen(b: any, user: any, a: any, ej: any, oleh: string): Promise<Response> {
  const uid = user.id as string;
  if (ej) return out({ error: "Akaun ini sudah menjadi ejen." }, 409);
  if (!a) return out({ error: "Hanya akaun ahli boleh ditukar kepada ejen." }, 400);
  if (!a.diluluskan_pada) return out({ error: "Sahkan pendaftaran ahli ini dahulu." }, 400);
  const fee = bacaFee(b?.fee);
  if (fee === undefined) return out({ error: "Fee pengurusan tidak sah." }, 400);
  const { data: row, error: rErr } = await admin.from("ejen")
    .insert({
      user_id: uid, nama: a.nama, nama_pengguna: a.nama_pengguna, telefon: a.telefon, didaftar_oleh: oleh, fee_jumlah: fee,
      ...(fee && b?.fee_diterima === true ? { fee_diterima_pada: new Date().toISOString() } : {}),
    })
    .select("no_ejen, created_at, aktif, fee_jumlah, fee_diterima_pada").single();
  if (rErr || !row) return out({ error: "Tidak dapat simpan rekod ejen: " + (rErr?.message ?? "ralat") }, 500);
  const { error: dErr } = await admin.from("ahli").delete().eq("user_id", uid);
  if (dErr) {
    await admin.from("ejen").delete().eq("user_id", uid);
    return out({ error: "Tidak dapat tukar akaun: " + dErr.message }, 500);
  }
  await admin.from("purchases").delete().eq("order_number", "AHLI-" + String(a.no_ahli).padStart(4, "0"));
  await admin.auth.admin.updateUserById(uid, { user_metadata: { ...(user.user_metadata ?? {}), jenis: "ejen" } });
  return out({
    user_id: uid, no_ejen: row.no_ejen, nama: a.nama, nama_pengguna: a.nama_pengguna, email: (user.email ?? "").toLowerCase(),
    didaftar: row.created_at, aktif: row.aktif, fee_jumlah: row.fee_jumlah, fee_diterima_pada: row.fee_diterima_pada,
  });
}

async function handle(req: Request): Promise<Response> {
  if (!SERVICE_KEY) {
    return out({ error: "Kunci rahsia tiada. Tambah secret SERVICE_KEY (kunci sb_secret_...) dalam Edge Functions > Secrets." }, 500);
  }
  admin ??= createClient(Deno.env.get("SUPABASE_URL")!, SERVICE_KEY, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  // 1. Siapa yang memanggil: admin, ejen aktif, atau bukan kedua-duanya?
  const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  const { data: who, error: whoErr } = await admin.auth.getUser(jwt);
  const callerId = who?.user?.id as string | undefined;
  const callerEmail = who?.user?.email?.toLowerCase();
  if (whoErr || !callerId || !callerEmail) return out({ error: "Sila log masuk semula." }, 401);
  const { data: admins, error: aErr } = await admin.from("admins").select("email");
  if (aErr) return out({ error: "Jadual admins belum ada. Jalankan admin-ahli.sql dahulu." }, 500);
  const isAdmin = (admins ?? []).some((a: { email: string }) => a.email.toLowerCase() === callerEmail);

  let ejen: { no_ejen: number; aktif: boolean } | null = null;
  if (!isAdmin) {
    const { data: e, error: eErr } = await admin.from("ejen").select("no_ejen, aktif").eq("user_id", callerId).maybeSingle();
    if (eErr) return out({ error: "Jadual ejen belum ada. Jalankan admin-ahli.sql terkini dahulu." }, 500);
    if (!e) return out({ error: "Akaun ini bukan admin atau ejen." }, 403);
    if (!e.aktif) return out({ error: "Akaun ejen anda tidak aktif. Sila hubungi Planet Poton." }, 403);
    ejen = e;
  }

  let b: any;
  try { b = await req.json(); } catch { return out({ error: "Data tidak sah." }, 400); }
  const tindakan = String(b?.tindakan ?? "daftar");

  // Semua tindakan selain daftar ahli untuk admin sahaja.
  if (["buang", "lulus", "daftar_ejen", "betulkan", "tukar_ejen"].includes(tindakan) && !isAdmin) {
    return out({ error: "Hanya admin boleh buat tindakan ini." }, 403);
  }

  // Buang keahlian: padam akaun log masuk. Rekod ahli, peranti, anak dan ejen dipadam sekali (on delete cascade).
  // Rekod pembayaran sebenar dan rekod jualan ejen disimpan; hanya rekod akses "AHLI-..." dipadam.
  if (tindakan === "buang") {
    const uid = String(b?.user_id ?? "");
    if (!/^[0-9a-f-]{36}$/i.test(uid)) return out({ error: "Akaun tidak sah." }, 400);
    const { data: t, error: tErr } = await admin.auth.admin.getUserById(uid);
    if (tErr || !t?.user) return out({ error: "Akaun tidak dijumpai." }, 404);
    const raw = t.user.email ?? "";
    const temail = raw.toLowerCase();
    if (temail && temail === callerEmail) return out({ error: "Anda tidak boleh buang akaun anda sendiri." }, 400);
    if ((admins ?? []).some((a: { email: string }) => a.email.toLowerCase() === temail)) {
      return out({ error: "Akaun admin tidak boleh dibuang di sini. Keluarkan e-mel itu daripada jadual admins dahulu." }, 400);
    }
    const { error: dErr } = await admin.auth.admin.deleteUser(uid);
    if (dErr) return out({ error: "Tidak dapat buang akaun: " + dErr.message }, 500);
    if (temail) {
      const emails = [...new Set([raw, temail])];
      await admin.from("purchases").delete().in("email", emails).like("order_number", "AHLI-%");
      await admin.from("kid_limits").delete().in("email", emails);
    }
    return out({ dibuang: true, email: temail });
  }

  // Sahkan ahli yang didaftar oleh ejen tanpa kredit (selepas bayaran diterima): buka akaun log masuk.
  if (tindakan === "lulus") {
    const uid = String(b?.user_id ?? "");
    if (!/^[0-9a-f-]{36}$/i.test(uid)) return out({ error: "Akaun tidak sah." }, 400);
    const { data: a, error: aErr2 } = await admin.from("ahli").select("nama, diluluskan_pada").eq("user_id", uid).maybeSingle();
    if (aErr2) return out({ error: "Tidak dapat baca rekod ahli: " + aErr2.message }, 500);
    if (!a) return out({ error: "Ahli tidak dijumpai." }, 404);
    const { error: uErr } = await admin.auth.admin.updateUserById(uid, { ban_duration: "none" });
    if (uErr) return out({ error: "Tidak dapat buka akaun: " + uErr.message }, 500);
    const bila = a.diluluskan_pada ?? new Date().toISOString();
    if (!a.diluluskan_pada) {
      const { error: lErr } = await admin.from("ahli").update({ diluluskan_pada: bila }).eq("user_id", uid);
      if (lErr) return out({ error: "Tidak dapat simpan kelulusan: " + lErr.message }, 500);
    }
    await admin.from("jualan_ejen").update({ diluluskan_pada: bila }).eq("ahli_id", uid).is("diluluskan_pada", null);
    return out({ diluluskan: true, nama: a.nama, diluluskan_pada: bila });
  }

  // Betulkan nama, e-mel atau telefon akaun sedia ada, atau tukar ahli yang tersalah daftar kepada ejen.
  // Akaun log masuk yang sama dikekalkan, jadi kata laluan, anak dan bintang tidak terjejas.
  if (tindakan === "betulkan" || tindakan === "tukar_ejen") {
    const uid = String(b?.user_id ?? "");
    if (!/^[0-9a-f-]{36}$/i.test(uid)) return out({ error: "Akaun tidak sah." }, 400);
    const { data: t, error: tErr } = await admin.auth.admin.getUserById(uid);
    if (tErr || !t?.user) return out({ error: "Akaun tidak dijumpai." }, 404);
    const raw = t.user.email ?? "";
    const lama = raw.toLowerCase();
    if ((admins ?? []).some((a: { email: string }) => a.email.toLowerCase() === lama)) {
      return out({ error: "Akaun admin tidak boleh diubah di sini." }, 400);
    }
    const { data: a, error: e1 } = await admin.from("ahli")
      .select("nama, no_ahli, nama_pengguna, telefon, diluluskan_pada, created_at").eq("user_id", uid).maybeSingle();
    const { data: ej, error: e2 } = await admin.from("ejen")
      .select("nama, no_ejen, nama_pengguna, telefon, created_at").eq("user_id", uid).maybeSingle();
    if (e1 || e2) return out({ error: "Tidak dapat baca rekod akaun: " + (e1 ?? e2).message }, 500);
    return tindakan === "betulkan"
      ? await betulkan(b, t.user, raw, a, ej)
      : await tukarEjen(b, t.user, a, ej, callerEmail);
  }

  const nama = String(b?.nama ?? "").trim().replace(/\s+/g, " ");
  const emel = String(b?.email ?? "").trim().toLowerCase();
  const pass = String(b?.kata_laluan ?? "");
  const salah = semak(nama, emel, pass);
  if (salah) return out({ error: salah }, 400);

  // 2. Daftar ejen baharu (admin sahaja). Nombor ejen dijana automatik dan dipaparkan sebagai EP-0001.
  if (tindakan === "daftar_ejen") {
    const tel = String(b?.telefon ?? "").trim().replace(/\s+/g, " ");
    if (tel.length > 20) return out({ error: "Nombor telefon terlalu panjang." }, 400);
    // Fee pengurusan ditetapkan bagi setiap ejen (kosong atau 0 = tiada fee).
    const feeJumlah = bacaFee(b?.fee);
    if (feeJumlah === undefined) return out({ error: "Fee pengurusan tidak sah." }, 400);
    const ak = await buatAkaun(emel, pass, nama, "ejen");
    if (ak.res) return ak.res;
    const { data: row, error: rErr } = await admin.from("ejen")
      .insert({
        user_id: ak.uid, nama, telefon: tel || null, didaftar_oleh: callerEmail, fee_jumlah: feeJumlah,
        // Jika fee ada dan belum diterima, akaun ejen tidak aktif sehingga admin tandakan fee sudah diterima.
        ...(feeJumlah && b?.fee_diterima === true ? { fee_diterima_pada: new Date().toISOString() } : {}),
      })
      .select("no_ejen, created_at, aktif, fee_jumlah, fee_diterima_pada").single();
    if (rErr || !row) {
      await admin.auth.admin.deleteUser(ak.uid);
      return out({ error: "Tidak dapat simpan rekod ejen: " + (rErr?.message ?? "ralat") }, 500);
    }
    return out({
      user_id: ak.uid, no_ejen: row.no_ejen, nama, email: ak.email, didaftar: row.created_at,
      aktif: row.aktif, fee_jumlah: row.fee_jumlah, fee_diterima_pada: row.fee_diterima_pada,
    });
  }

  if (tindakan !== "daftar") return out({ error: "Tindakan tidak dikenali." }, 400);

  // 3. Daftar ahli baharu. Semua ahli mendapat akses penuh (semua permainan dibuka).
  //    Ejen: jika ada kredit, satu kredit digunakan dan ahli terus aktif; jika tiada, ahli menunggu
  //    pengesahan admin sebelum boleh log masuk.
  const penuh = true;
  const telAhli = String(b?.telefon ?? "").trim().replace(/\s+/g, " ");
  if (telAhli.length > 20) return out({ error: "Nombor telefon terlalu panjang." }, 400);
  let harga = 0;
  let guna = false;            // ejen menggunakan satu kredit untuk pendaftaran ini
  let baki: number | null = null;
  if (ejen) {
    const { data: tp, error: tpErr } = await admin.from("tetapan_ejen").select("harga_ahli").maybeSingle();
    if (tpErr || !tp) return out({ error: "Tetapan ejen belum ada. Jalankan admin-ahli.sql terkini dahulu." }, 500);
    harga = Number(tp.harga_ahli);
    const { data: k, error: kErr } = await admin.rpc("ejen_guna_kredit", { p_ejen: callerId });
    if (kErr) return out({ error: "Sistem kredit belum ada. Jalankan admin-ahli.sql terkini dahulu." }, 500);
    if (typeof k === "number") { guna = true; baki = k; }
  }
  // Jika pendaftaran gagal selepas kredit digunakan, kredit itu dipulangkan.
  const pulang = async () => { if (guna) await admin.rpc("ejen_pulang_kredit", { p_ejen: callerId }); };
  const tunggu = !!ejen && !guna;

  const ak = await buatAkaun(emel, pass, nama, "ahli", tunggu);
  if (ak.res) { await pulang(); return ak.res; }
  const uid = ak.uid!;
  const email = ak.email!;

  // Simpan rekod ahli (nombor ahli dijana automatik).
  const { data: row, error: rErr } = await admin.from("ahli")
    .insert({
      user_id: uid, nama, akses_penuh: penuh, didaftar_oleh: callerEmail,
      telefon: telAhli || null,
      ...(ejen ? { ejen_id: callerId, diluluskan_pada: tunggu ? null : new Date().toISOString() } : {}),
    })
    .select("no_ahli, created_at").single();
  if (rErr || !row) {
    await admin.auth.admin.deleteUser(uid);
    await pulang();
    return out({ error: "Tidak dapat simpan rekod ahli: " + (rErr?.message ?? "ralat") }, 500);
  }

  // Ejen: rekod pendaftaran di bawah ejen. Jika gagal, akaun ahli dibatalkan dan kredit dipulangkan.
  if (ejen) {
    const { error: sErr } = await admin.from("jualan_ejen")
      .insert({
        ejen_id: callerId, no_ejen: ejen.no_ejen, ahli_id: uid, nama_ahli: nama,
        no_ahli: row.no_ahli, jumlah: harga, peratus: 0, guna_kredit: guna,
        diluluskan_pada: tunggu ? null : new Date().toISOString(),
      });
    if (sErr) {
      await admin.auth.admin.deleteUser(uid);
      await pulang();
      return out({ error: "Tidak dapat simpan rekod pendaftaran: " + (sErr?.message ?? "ralat") }, 500);
    }
  }

  // Akses penuh: buka semua permainan (sama seperti pembelian).
  if (penuh) {
    await admin.from("purchases").upsert(
      { order_number: "AHLI-" + String(row.no_ahli).padStart(4, "0"), email, amount: ejen ? harga : 0 },
      { onConflict: "order_number" },
    );
  }

  return out({
    no_ahli: row.no_ahli, nama, email, akses_penuh: penuh, didaftar: row.created_at,
    telefon: telAhli || null, menunggu_kelulusan: tunggu,
    ...(ejen ? { no_ejen: ejen.no_ejen, guna_kredit: guna, baki_kredit: baki } : {}),
  });
}
