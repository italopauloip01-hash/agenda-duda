-- O robô do WhatsApp perguntava à função bot-whatsapp "tem mensagem?" a cada 8 s por conta (36 mil chamadas
-- por dia; o grátis é 500 mil por mês). Agora é o contrário: o banco AVISA o robô pelo Realtime.
--  · entrou mensagem na fila            → aviso 'fila' (na hora)
--  · pediram conectar/desconectar no app → aviso 'contas' (na hora)
--  · venceu lembrete/cobrança/avaliação → aviso 'fila' (conferência a cada 5 min DENTRO do banco, pg_cron)
-- O aviso leva só o id da conta, nunca dados de cliente. O nome do canal sai do hash da chave mestra
-- (config_privada): só o robô consegue calcular.
create extension if not exists pg_cron;

create or replace function public.avisar_robo(p_evento text, p_owner uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare h text;
begin
  select valor into h from public.config_privada where chave = 'robo_mestre_hash';
  if h is null then return; end if;
  perform realtime.send(jsonb_build_object('owner', p_owner), p_evento,
    'robo-' || encode(sha256(convert_to('canal:' || h, 'UTF8')), 'hex'), false);
exception when others then
  raise warning 'avisar_robo: %', sqlerrm; -- o aviso nunca pode impedir de salvar
end $$;

create or replace function public.trg_avisar_fila()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform public.avisar_robo('fila', new.owner_id);
  return null;
end $$;
drop trigger if exists avisar_robo_fila on public.fila_whatsapp;
create trigger avisar_robo_fila after insert on public.fila_whatsapp
  for each row when (new.status = 'pendente') execute function public.trg_avisar_fila();

create or replace function public.trg_avisar_contas()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform public.avisar_robo('contas', new.owner_id);
  return null;
end $$;
drop trigger if exists avisar_robo_contas on public.whatsapp_bot;
create trigger avisar_robo_contas after update on public.whatsapp_bot
  for each row when ((new.pedido is not null and new.pedido_em is distinct from old.pedido_em) or new.liberado is distinct from old.liberado)
  execute function public.trg_avisar_contas();
drop trigger if exists avisar_robo_conta_nova on public.whatsapp_bot;
create trigger avisar_robo_conta_nova after insert on public.whatsapp_bot
  for each row when (new.liberado) execute function public.trg_avisar_contas();

-- Contas com algo a fazer AGORA. Mesmas regras de gerarLembretes / lembrarPagamentos / pedirAvaliacoes
-- (bot-whatsapp/index.ts): se mudar lá, mude aqui — senão o robô é chamado à toa ou deixa de ser chamado.
create or replace function public.robo_contas_com_tarefa()
returns setof uuid language sql stable security definer set search_path = '' as $$
  with c as (
    select b.owner_id, coalesce(p.whatsapp_auto, false) as auto,
      coalesce(p.lembrete1_h, 24) as l1, coalesce(p.lembrete2_h, 5) as l2, coalesce(p.cobranca_h, 5) as cob,
      case when jsonb_typeof(p.modelos->'desligadas') = 'array' then p.modelos->'desligadas' else '[]'::jsonb end as desl,
      extract(hour from now() at time zone 'America/Sao_Paulo') as h,
      (now() at time zone 'America/Sao_Paulo')::date as hoje
    from public.whatsapp_bot b join public.perfil p on p.owner_id = b.owner_id
    where b.liberado and b.conectado
  )
  select c.owner_id from c
  where
    -- rede de segurança: aviso perdido, ou envio que ficou no meio
    exists (select 1 from public.fila_whatsapp f where f.owner_id = c.owner_id
      and ((f.status = 'pendente' and f.criado_em < now() - interval '1 minute')
        or (f.status = 'enviando' and f.criado_em < now() - interval '6 minutes')))
    -- lembretes
    or (c.auto and c.h >= 7 and c.h < 21 and greatest(c.l1, c.l2) > 0 and exists (
      select 1 from public.agendamentos a join public.clientes k on k.id = a.cliente_id
      where a.owner_id = c.owner_id and coalesce(k.telefone, '') <> ''
        and (a.status = 'confirmado' or (a.status = 'agendado' and a.origem is distinct from 'online'))
        and a.inicio > now() and a.inicio < now() + make_interval(hours => greatest(c.l1, c.l2))
        and a.criado_em <= now() - interval '30 minutes'
        and case
          when a.lembrete5_em is not null then false
          when a.inicio <= now() + make_interval(hours => least(nullif(c.l1, 0), nullif(c.l2, 0))) then not c.desl ? 'lembrete5'
          else c.l1 > 0 and c.l2 > 0 and a.lembrete24_em is null and not c.desl ? 'lembrete24' end))
    -- cobrança
    or (c.auto and c.h >= 8 and c.h < 21 and c.cob > 0 and not c.desl ? 'cobranca' and exists (
      select 1 from public.agendamentos a join public.clientes k on k.id = a.cliente_id
      where a.owner_id = c.owner_id and coalesce(k.telefone, '') <> ''
        and a.status = 'concluido' and a.cobranca_auto_em is null and a.valor > 0
        and a.fim < now() - make_interval(hours => c.cob) and a.fim > now() - make_interval(hours => c.cob + 14)
        and (a.pagar_ate is null or a.pagar_ate <= c.hoje)
        and a.valor - coalesce((select sum(g.valor) from public.pagamentos g where g.agendamento_id = a.id), 0) >= 0.01))
    -- avaliação
    or (c.auto and c.h >= 8 and c.h < 21 and not c.desl ? 'avaliacao' and exists (
      select 1 from public.agendamentos a join public.clientes k on k.id = a.cliente_id
      where a.owner_id = c.owner_id and coalesce(k.telefone, '') <> ''
        and a.status = 'concluido' and a.avaliacao_pedida_em is null
        and a.fim < now() - interval '1 hour' and a.fim > now() - interval '3 days'))
$$;

create or replace function public.robo_conferir()
returns void language plpgsql security definer set search_path = '' as $$
declare o uuid;
begin
  for o in select public.robo_contas_com_tarefa() loop perform public.avisar_robo('fila', o); end loop;
end $$;

revoke all on function public.avisar_robo(text, uuid), public.trg_avisar_fila(), public.trg_avisar_contas(),
  public.robo_contas_com_tarefa(), public.robo_conferir() from public, anon, authenticated;

select cron.schedule('robo-conferir', '*/5 * * * *', 'select public.robo_conferir()');
select cron.schedule('robo-limpar-historico', '17 6 * * *', $$delete from cron.job_run_details where end_time < now() - interval '3 days'$$);
