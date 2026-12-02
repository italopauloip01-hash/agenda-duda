-- Robô do WhatsApp para várias contas: cada profissional vincula o próprio WhatsApp pelo app.
-- O app pede (robo_conectar / robo_desconectar); o robô do computador vê o pedido, gera o código
-- de vinculação e grava aqui; o app mostra o código para a profissional digitar no celular.
-- Segurança:
--  · só contas LIBERADAS (liberado = true, ligado pelo administrador) podem usar o robô;
--  · a profissional não altera esta tabela direto (só lê a própria linha); muda só pelas funções abaixo;
--  · um pedido por minuto, número validado (55 + DDD + número);
--  · o robô fala com o servidor com uma chave mestra (só o hash fica no banco: config_privada 'robo_mestre_hash').
alter table public.whatsapp_bot
  add column if not exists liberado boolean not null default false,
  add column if not exists pedido text check (pedido in ('parear', 'desconectar')),
  add column if not exists pedido_numero text,
  add column if not exists pedido_em timestamptz,
  add column if not exists codigo text,
  add column if not exists codigo_em timestamptz,
  add column if not exists erro text;

-- a Duda já usa o robô
update public.whatsapp_bot set liberado = true where owner_id = '06008e38-cf79-4a16-a7cf-8405aaec3430';

create or replace function public.robo_conectar(p_numero text)
 returns json language plpgsql security definer set search_path to 'public' as $$
declare uid uuid := auth.uid(); b whatsapp_bot; n text := regexp_replace(coalesce(p_numero, ''), '\D', '', 'g');
begin
  if uid is null then return json_build_object('erro', 'Entre na sua conta de novo.'); end if;
  if length(n) in (10, 11) then n := '55' || n; end if;
  if n !~ '^55[1-9][0-9]{9,10}$' then return json_build_object('erro', 'Número inválido. Use DDD + número, ex.: (33) 99999-9999.'); end if;
  select * into b from whatsapp_bot where owner_id = uid for update;
  if not found or not b.liberado then return json_build_object('erro', 'O robô ainda não foi liberado para a sua conta. Fale com o suporte do Bellisa.'); end if;
  if b.pedido_em > now() - interval '60 seconds' then return json_build_object('erro', 'Aguarde 1 minuto antes de pedir outro código.'); end if;
  update whatsapp_bot set pedido = 'parear', pedido_numero = n, pedido_em = now(), codigo = null, codigo_em = null, erro = null
   where owner_id = uid;
  return json_build_object('ok', true);
end $$;

create or replace function public.robo_desconectar()
 returns json language plpgsql security definer set search_path to 'public' as $$
declare uid uuid := auth.uid(); b whatsapp_bot;
begin
  if uid is null then return json_build_object('erro', 'Entre na sua conta de novo.'); end if;
  select * into b from whatsapp_bot where owner_id = uid for update;
  if not found or not b.liberado then return json_build_object('erro', 'O robô não está liberado para a sua conta.'); end if;
  if b.pedido_em > now() - interval '60 seconds' then return json_build_object('erro', 'Aguarde 1 minuto e tente de novo.'); end if;
  update whatsapp_bot set pedido = 'desconectar', pedido_numero = null, pedido_em = now(), codigo = null, codigo_em = null, erro = null
   where owner_id = uid;
  return json_build_object('ok', true);
end $$;

revoke all on function public.robo_conectar(text) from public, anon;
revoke all on function public.robo_desconectar() from public, anon;
grant execute on function public.robo_conectar(text) to authenticated;
grant execute on function public.robo_desconectar() to authenticated;
