// Backup diário da agenda (ver supabase/038_backup.sql). Só LÊ: não existe aqui nenhuma ação que grave ou apague.
// Autenticação: x-robo-key, a mesma chave mestra do robô (hash em config_privada 'robo_mestre_hash').
// POST {acao:'dados'}                  → todas as tabelas + lista de arquivos (texto JSON)
// POST {acao:'arquivo', bucket, nome}  → o arquivo (foto ou comprovante)
// POST x-acao: conferir, {p_tabelas}   → carrega o backup em tabelas temporárias e devolve contagem e md5
import { createClient } from "jsr:@supabase/supabase-js@2";

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
const sha256 = async (s: string) =>
  [...new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)))]
    .map((b) => b.toString(16).padStart(2, "0")).join("");

Deno.serve(async (req) => {
  if (req.method !== "POST") return json(405, { erro: "metodo" });
  const chave = req.headers.get("x-robo-key") || "";
  if (chave.length < 32) return json(401, { erro: "chave" });
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const { data: m, error: eM } = await admin.from("config_privada").select("chave").eq("chave", "robo_mestre_hash")
    .eq("valor", await sha256(chave)).maybeSingle();
  if (eM) return json(503, { erro: "banco indisponível" });
  if (!m) return json(401, { erro: "chave" });

  if (req.headers.get("x-acao") === "conferir") {
    // o texto vai direto para o banco: ler e reescrever aqui trocaria 50.00 por 50 e a conferência falharia
    const k = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const r = await fetch(Deno.env.get("SUPABASE_URL") + "/rest/v1/rpc/backup_conferir", { method: "POST",
      headers: { apikey: k, Authorization: "Bearer " + k, "Content-Type": "application/json" }, body: await req.text() });
    return new Response(await r.text(), { status: r.ok ? 200 : 503, headers: { "Content-Type": "application/json" } });
  }
  const corpo = await req.json().catch(() => ({}));
  if (corpo.acao === "dados") {
    const { data, error } = await admin.rpc("backup_agenda");
    if (error || typeof data !== "string") return json(503, { erro: error?.message || "sem dados" });
    return new Response(data, { headers: { "Content-Type": "application/json" } });
  }
  if (corpo.acao === "arquivo") {
    const { data, error } = await admin.storage.from(String(corpo.bucket)).download(String(corpo.nome));
    if (error || !data) return json(404, { erro: error?.message || "arquivo" });
    return new Response(data, { headers: { "Content-Type": "application/octet-stream" } });
  }
  return json(400, { erro: "acao" });
});
