-- Etapa 2 do robô no computador: lembretes, cobranças, avaliações e respostas são decididos lá (bellisa-whatsapp).
-- O robô guarda uma cópia da agenda e fala direto com estas funções (sem função de borda):
--  · robo_agenda    → a cópia da agenda de uma conta (só manda os dados se mudaram desde a última vez)
--  · robo_reservar  → "posso mandar este lembrete?": confere na hora, marca como mandado e põe na fila
--  · robo_notificar → aviso para a profissional no app
-- E o banco avisa o robô ('agenda') quando algo da agenda muda.
-- Só responde com a chave mestra (cabeçalho x-robo-key) e para conta liberada, como a função bot-whatsapp.
-- Nada aqui apaga dados. A geração antiga (bot-whatsapp/pendentes) continua como reserva: as duas marcam as
-- mesmas colunas (lembrete24_em…), então a mesma mensagem nunca sai duas vezes.

create or replace function public.robo_autorizado(p_owner uuid)
returns void language plpgsql stable security definer set search_path = '' as $$
declare k text := coalesce(nullif(current_setting('request.headers', true), '')::json->>'x-robo-key', '');
begin
  if length(k) < 32 or not exists (select 1 from public.config_privada where chave = 'robo_mestre_hash'
      and valor = encode(sha256(convert_to(k, 'UTF8')), 'hex')) then
    raise sqlstate 'PT401' using message = 'chave';
  end if;
  if not exists (select 1 from public.whatsapp_bot where owner_id = p_owner and liberado) then
    raise sqlstate 'PT403' using message = 'conta nao liberada';
  end if;
end $$;

create or replace function public.robo_agenda(p_owner uuid, p_versao text default null)
returns jsonb language plpgsql stable security definer set search_path = '' set timezone = 'UTC' as $$
declare d jsonb; v text;
begin
  perform public.robo_autorizado(p_owner);
  select jsonb_build_object(
    'perfil', jsonb_build_object('nome', p.nome, 'slug', p.slug, 'agendamento_online', p.agendamento_online,
      'whatsapp_auto', p.whatsapp_auto, 'textos', p.modelos->'textos', 'desligadas', p.modelos->'desligadas',
      'lembrete1_h', p.lembrete1_h, 'lembrete2_h', p.lembrete2_h, 'cobranca_h', p.cobranca_h,
      'antecedencia_min', p.antecedencia_min, 'dias_frente', p.dias_frente, 'endereco', p.endereco),
    'servicos', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'nome', s.nome, 'tipo', s.tipo, 'duracao_min', s.duracao_min,
        'intervalo_min', s.intervalo_min, 'preco', s.preco, 'preco_promo', s.preco_promo) order by s.tipo, s.nome, s.id)
      from public.servicos s where s.owner_id = p_owner and s.ativo), '[]'),
    'horarios', (select jsonb_agg(jsonb_build_object('dia', g, 'abre', h.abre, 'fecha', h.fecha,
        'almoco_inicio', h.almoco_inicio, 'almoco_fim', h.almoco_fim) order by g)
      from generate_series(0, 6) g, lateral public.horario_do_dia(p_owner, g) h),
    'bloqueios', coalesce((select jsonb_agg(jsonb_build_object('inicio', b.inicio, 'fim', b.fim) order by b.inicio, b.id)
      from public.bloqueios b where b.owner_id = p_owner and b.fim > now() - interval '1 day'), '[]'),
    'agendamentos', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'inicio', a.inicio, 'fim', a.fim, 'status', a.status,
        'origem', a.origem, 'criado_em', a.criado_em, 'servico_nome', a.servico_nome, 'valor', a.valor, 'pagar_ate', a.pagar_ate,
        'lembrete24_em', a.lembrete24_em, 'lembrete5_em', a.lembrete5_em, 'cobranca_auto_em', a.cobranca_auto_em,
        'avaliacao_pedida_em', a.avaliacao_pedida_em, 'token', a.avaliacao_token, 'nome', k.nome, 'telefone', k.telefone,
        'pago', coalesce((select sum(g.valor) from public.pagamentos g where g.agendamento_id = a.id), 0),
        'avaliado', exists (select 1 from public.avaliacoes v where v.agendamento_id = a.id)) order by a.inicio, a.id)
      from public.agendamentos a left join public.clientes k on k.id = a.cliente_id
      where a.owner_id = p_owner and a.fim > now() - interval '8 days' and a.status not in ('cancelado', 'faltou')), '[]'))
  into d from public.perfil p where p.owner_id = p_owner;
  if d is null then raise sqlstate 'PT404' using message = 'perfil'; end if;
  v := md5(d::text);
  return jsonb_build_object('versao', v, 'dados', case when v is distinct from p_versao then d end);
end $$;

create or replace function public.robo_reservar(p_owner uuid, p_id uuid, p_tipo text, p_agendamento uuid, p_texto text,
  p_inicio timestamptz default null, p_falta numeric default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare a public.agendamentos; tel text; st text;
begin
  perform public.robo_autorizado(p_owner);
  if p_tipo not in ('lembrete24', 'lembrete5', 'cobranca', 'avaliacao') then raise sqlstate 'PT400' using message = 'tipo'; end if;
  -- mesma reserva repetida (a resposta se perdeu no caminho): confirma de novo, sem criar outra
  select f.telefone, f.status into tel, st from public.fila_whatsapp f where f.id = p_id and f.owner_id = p_owner;
  if found then return jsonb_build_object('ok', st <> 'erro', 'telefone', tel); end if;

  select * into a from public.agendamentos where id = p_agendamento and owner_id = p_owner for update;
  if not found then return jsonb_build_object('ok', false, 'motivo', 'sem agendamento'); end if;
  if not exists (select 1 from public.perfil where owner_id = p_owner and whatsapp_auto) then
    return jsonb_build_object('ok', false, 'motivo', 'robô desligado no app'); end if;
  select regexp_replace(coalesce(k.telefone, ''), '\D', '', 'g') into tel from public.clientes k where k.id = a.cliente_id;
  if length(tel) in (10, 11) then tel := '55' || tel; end if;
  if tel is null or tel !~ '^\d{12,13}$' then return jsonb_build_object('ok', false, 'motivo', 'telefone'); end if;

  if p_tipo in ('lembrete24', 'lembrete5') then
    if a.status not in ('agendado', 'confirmado') or a.inicio <= now() or a.inicio is distinct from p_inicio
      or a.lembrete5_em is not null or (p_tipo = 'lembrete24' and a.lembrete24_em is not null) then
      return jsonb_build_object('ok', false, 'motivo', 'mudou'); end if;
    -- o lembrete mais perto do horário marca os dois
    update public.agendamentos set lembrete24_em = coalesce(lembrete24_em, now()),
      lembrete5_em = case when p_tipo = 'lembrete5' then now() else lembrete5_em end where id = a.id;
  elsif p_tipo = 'cobranca' then
    if a.status <> 'concluido' or a.cobranca_auto_em is not null
      or a.pagar_ate > (now() at time zone 'America/Sao_Paulo')::date
      or round(a.valor - coalesce((select sum(g.valor) from public.pagamentos g where g.agendamento_id = a.id), 0), 2) is distinct from round(p_falta, 2) then
      return jsonb_build_object('ok', false, 'motivo', 'mudou'); end if;
    update public.agendamentos set cobranca_auto_em = now() where id = a.id;
  else
    if a.status <> 'concluido' or a.avaliacao_pedida_em is not null
      or exists (select 1 from public.avaliacoes v where v.agendamento_id = a.id) then
      return jsonb_build_object('ok', false, 'motivo', 'mudou'); end if;
    update public.agendamentos set avaliacao_pedida_em = now() where id = a.id;
  end if;
  -- 'enviando' = já está com o robô. Se ele cair antes de mandar, volta para a fila sozinha (regra antiga dos 5 min)
  insert into public.fila_whatsapp (id, owner_id, telefone, texto, tipo, agendamento_id, status)
    values (p_id, p_owner, tel, left(p_texto, 2000), p_tipo, a.id, 'enviando');
  return jsonb_build_object('ok', true, 'telefone', tel);
end $$;

create or replace function public.robo_notificar(p_owner uuid, p_id uuid, p_icone text, p_texto text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.robo_autorizado(p_owner);
  insert into public.notificacoes (id, owner_id, icone, texto) values (p_id, p_owner, left(p_icone, 8), left(p_texto, 300))
    on conflict (id) do nothing;
end $$;

-- algo da agenda mudou → avisa o robô daquela conta (1 aviso por comando, mesmo que mexa em mil linhas)
create or replace function public.trg_avisar_agenda()
returns trigger language plpgsql security definer set search_path = '' as $$
declare o uuid;
begin
  for o in select distinct m.owner_id from mudou m join public.whatsapp_bot b on b.owner_id = m.owner_id where b.liberado loop
    perform public.avisar_robo('agenda', o);
  end loop;
  return null;
exception when others then
  raise warning 'trg_avisar_agenda: %', sqlerrm; -- o aviso nunca pode impedir de salvar
  return null;
end $$;

do $$
declare t text;
begin
  foreach t in array array['agendamentos', 'clientes', 'servicos', 'horarios', 'bloqueios', 'perfil', 'pagamentos'] loop
    execute format('create or replace trigger avisar_agenda_i after insert on public.%I referencing new table as mudou for each statement execute function public.trg_avisar_agenda()', t);
    execute format('create or replace trigger avisar_agenda_u after update on public.%I referencing new table as mudou for each statement execute function public.trg_avisar_agenda()', t);
    execute format('create or replace trigger avisar_agenda_d after delete on public.%I referencing old table as mudou for each statement execute function public.trg_avisar_agenda()', t);
  end loop;
end $$;

revoke all on function public.robo_autorizado(uuid), public.trg_avisar_agenda(), public.robo_agenda(uuid, text),
  public.robo_reservar(uuid, uuid, text, uuid, text, timestamptz, numeric), public.robo_notificar(uuid, uuid, text, text)
  from public, anon, authenticated;
grant execute on function public.robo_agenda(uuid, text), public.robo_reservar(uuid, uuid, text, uuid, text, timestamptz, numeric),
  public.robo_notificar(uuid, uuid, text, text) to anon;
