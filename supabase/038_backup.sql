-- Backup diário da agenda. Quem chama é a função de borda backup-agenda, a pedido do computador (backup.mjs).
--  · backup_agenda()          → todas as tabelas do public, do MESMO instante, com contagem e md5 de cada uma
--  · backup_conferir(tabelas) → carrega um backup em tabelas TEMPORÁRIAS e devolve contagem e md5 (prova que
--                               o arquivo guardado restaura igual); não toca em nenhuma tabela de verdade
-- Tabela nova entra sozinha. Ficam de fora só as que guardam segredos: config_privada, google_conexao,
-- push_inscricoes. Das contas de acesso vai só id/e-mail (nunca a senha, nem o hash dela).
create or replace function public.backup_agenda()
returns text language plpgsql stable security definer
set search_path = '' set timezone = 'UTC' as $$ -- stable = uma foto só do banco para todas as tabelas
declare t text; linhas jsonb; n bigint; h text; dados jsonb := '{}'; conf jsonb := '{}';
begin
  for t in select c.relname from pg_catalog.pg_class c
    where c.relnamespace = 'public'::regnamespace and c.relkind = 'r'
      and c.relname not in ('config_privada', 'google_conexao', 'push_inscricoes') order by 1
  loop
    execute format('select coalesce(jsonb_agg(to_jsonb(x)), ''[]''), count(*), md5(coalesce(string_agg(x::text, E''\n'' order by x::text collate "C"), '''')) from public.%I x', t)
      into linhas, n, h;
    dados := dados || jsonb_build_object(t, linhas);
    conf := conf || jsonb_build_object(t, jsonb_build_object('linhas', n, 'md5', h));
  end loop;
  return jsonb_build_object(
    'versao', 1, 'em', now(), 'conferencia', conf, 'tabelas', dados,
    'contas', (select jsonb_agg(jsonb_build_object('id', id, 'email', email, 'criado_em', created_at)) from auth.users),
    'arquivos', (select coalesce(jsonb_agg(jsonb_build_object('bucket', bucket_id, 'nome', name,
        'etag', metadata->>'eTag', 'tamanho', (metadata->>'size')::bigint, 'tipo', metadata->>'mimetype')), '[]') from storage.objects),
    -- desenho do banco, para remontar num projeto novo
    'estrutura', jsonb_build_object(
      'colunas', (select jsonb_agg(jsonb_build_object('tabela', c.relname, 'coluna', a.attname, 'tipo', format_type(a.atttypid, a.atttypmod),
          'obrigatoria', a.attnotnull, 'padrao', pg_get_expr(d.adbin, d.adrelid)) order by c.relname, a.attnum)
        from pg_catalog.pg_class c join pg_catalog.pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
        left join pg_catalog.pg_attrdef d on d.adrelid = c.oid and d.adnum = a.attnum
        where c.relnamespace = 'public'::regnamespace and c.relkind = 'r'),
      'restricoes', (select jsonb_agg(jsonb_build_object('tabela', conrelid::regclass::text, 'nome', conname, 'def', pg_get_constraintdef(oid)))
        from pg_catalog.pg_constraint where connamespace = 'public'::regnamespace and conrelid <> 0),
      'indices', (select jsonb_agg(indexdef) from pg_catalog.pg_indexes where schemaname = 'public'),
      'politicas', (select jsonb_agg(to_jsonb(p)) from pg_catalog.pg_policies p where schemaname in ('public', 'storage')),
      'gatilhos', (select jsonb_agg(pg_get_triggerdef(g.oid)) from pg_catalog.pg_trigger g join pg_catalog.pg_class c on c.oid = g.tgrelid
        where not g.tgisinternal and c.relnamespace = 'public'::regnamespace),
      'funcoes', (select jsonb_agg(pg_get_functiondef(f.oid)) from pg_catalog.pg_proc f
        where f.pronamespace = 'public'::regnamespace and f.prokind = 'f'
          and not exists (select 1 from pg_catalog.pg_depend x where x.objid = f.oid and x.deptype = 'e')))
  )::text;
end $$;

create or replace function public.backup_conferir(p_tabelas jsonb)
returns jsonb language plpgsql security definer
set search_path = '' set timezone = 'UTC' as $$
declare t text; n bigint; h text; conf jsonb := '{}';
begin
  for t in select jsonb_object_keys(p_tabelas) loop
    if to_regclass(format('public.%I', t)) is null then continue; end if;
    execute format('create temp table %I (like public.%I) on commit drop', 'bk_' || t, t);
    execute format('insert into pg_temp.%I select * from jsonb_populate_recordset(null::public.%I, $1)', 'bk_' || t, t) using p_tabelas->t;
    execute format('select count(*), md5(coalesce(string_agg(x::text, E''\n'' order by x::text collate "C"), '''')) from pg_temp.%I x', 'bk_' || t) into n, h;
    conf := conf || jsonb_build_object(t, jsonb_build_object('linhas', n, 'md5', h));
  end loop;
  return conf;
end $$;

revoke all on function public.backup_agenda(), public.backup_conferir(jsonb) from public, anon, authenticated;
grant execute on function public.backup_agenda(), public.backup_conferir(jsonb) to service_role;
