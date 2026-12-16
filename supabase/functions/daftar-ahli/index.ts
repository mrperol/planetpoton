// Planet Poton: daftar ahli baharu dan buang keahlian (dipanggil dari halaman admin)
// Hanya admin (e-mel dalam jadual public.admins) boleh guna fungsi ini.
// Akaun dibuat dengan kunci service role di pelayan, jadi kunci itu tidak pernah ada dalam kod permainan.
//
// Cara pasang: Supabase > Edge Functions > Deploy a new function > Via Editor,
// namakan "daftar-ahli", tampal fail ini, kemudian Deploy.
// Dalam tetapan fungsi, matikan "Verify JWT with legacy secret" (fungsi ini semak sendiri siapa yang memanggil).
// SUPABASE_URL dan SUPABASE_SERVICE_ROLE_KEY disediakan oleh Supabase secara automatik.
// Pilihan: secret MEMBER_DOMAIN (mesti sama dengan CONFIG.MEMBER_DOMAIN dalam index.html).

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

async function handle(req: Request): Promise<Response> {
  if (!SERVICE_KEY) {
    return out({ error: "Kunci rahsia tiada. Tambah secret SERVICE_KEY (kunci sb_secret_...) dalam Edge Functions > Secrets." }, 500);
  }
  admin ??= createClient(Deno.env.get("SUPABASE_URL")!, SERVICE_KEY, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  // 1. Siapa yang memanggil, dan adakah dia admin?
  const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  const { data: who, error: whoErr } = await admin.auth.getUser(jwt);
  const callerEmail = who?.user?.email?.toLowerCase();
  if (whoErr || !callerEmail) return out({ error: "Sila log masuk semula." }, 401);
  const { data: admins, error: aErr } = await admin.from("admins").select("email");
  if (aErr) return out({ error: "Jadual admins belum ada. Jalankan admin-ahli.sql dahulu." }, 500);
  if (!(admins ?? []).some((a: { email: string }) => a.email.toLowerCase() === callerEmail)) {
    return out({ error: "Akaun ini bukan admin." }, 403);
  }

  let b: any;
  try { b = await req.json(); } catch { return out({ error: "Data tidak sah." }, 400); }

  // Buang keahlian: padam akaun log masuk. Rekod ahli, peranti dan anak dipadam sekali (on delete cascade).
  // Rekod pembayaran sebenar disimpan; hanya rekod akses "AHLI-..." yang dibuat oleh halaman admin dipadam.
  if (b?.tindakan === "buang") {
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

  // 2. Semak maklumat ahli baharu.
  const nama = String(b?.nama ?? "").trim().replace(/\s+/g, " ");
  const user = String(b?.nama_pengguna ?? "").trim().toLowerCase();
  const pass = String(b?.kata_laluan ?? "");
  const penuh = b?.akses_penuh !== false;
  if (nama.length < 1 || nama.length > 40) return out({ error: "Nama mesti antara 1 hingga 40 aksara." }, 400);
  if (!/^[a-z0-9_]{3,20}$/.test(user)) {
    return out({ error: "Nama pengguna mesti 3 hingga 20 aksara: huruf kecil, nombor atau _ sahaja." }, 400);
  }
  if (pass.length < 8 || pass.length > 72) return out({ error: "Kata laluan mesti sekurang-kurangnya 8 aksara." }, 400);

  const { data: taken } = await admin.from("ahli").select("user_id").eq("nama_pengguna", user).maybeSingle();
  if (taken) return out({ error: "Nama pengguna ini sudah digunakan." }, 409);

  // 3. Buat akaun log masuk. Tiada e-mel dihantar.
  const email = `${user}@${DOMAIN}`;
  const { data: made, error: mkErr } = await admin.auth.admin.createUser({
    email, password: pass, email_confirm: true, user_metadata: { nama_pengguna: user, nama },
  });
  if (mkErr || !made?.user) {
    if (/already|registered|exists/i.test(mkErr?.message ?? "")) return out({ error: "Nama pengguna ini sudah digunakan." }, 409);
    return out({ error: "Tidak dapat buat akaun: " + (mkErr?.message ?? "ralat") }, 500);
  }
  const uid = made.user.id;

  // 4. Simpan rekod ahli (nombor ahli dijana automatik).
  const { data: row, error: rErr } = await admin.from("ahli")
    .insert({ user_id: uid, nama_pengguna: user, nama, akses_penuh: penuh, didaftar_oleh: callerEmail })
    .select("no_ahli, created_at").single();
  if (rErr || !row) {
    await admin.auth.admin.deleteUser(uid);
    return out({ error: "Tidak dapat simpan rekod ahli: " + (rErr?.message ?? "ralat") }, 500);
  }

  // 5. Akses penuh: buka semua permainan (sama seperti pembelian).
  if (penuh) {
    await admin.from("purchases").upsert(
      { order_number: "AHLI-" + String(row.no_ahli).padStart(4, "0"), email, amount: 0 },
      { onConflict: "order_number" },
    );
  }

  return out({ no_ahli: row.no_ahli, nama, nama_pengguna: user, email, akses_penuh: penuh, didaftar: row.created_at });
}
