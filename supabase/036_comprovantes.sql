-- Comprovante de pagamento que a cliente manda no WhatsApp (foto ou PDF).
-- O robô entrega para a função bot-whatsapp, que guarda no bucket privado "comprovantes"
-- (pasta = owner_id), liga ao atendimento em aberto, segura a cobrança automática e avisa a profissional.
alter table public.agendamentos add column if not exists comprovante text, add column if not exists comprovante_em timestamptz;
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('comprovantes', 'comprovantes', false, 8388608, array['image/jpeg','image/png','image/webp','application/pdf'])
on conflict (id) do nothing;
create policy "comprovantes: dona vê" on storage.objects for select to authenticated
  using (bucket_id = 'comprovantes' and (storage.foldername(name))[1] = (select auth.uid())::text);
create policy "comprovantes: dona apaga" on storage.objects for delete to authenticated
  using (bucket_id = 'comprovantes' and (storage.foldername(name))[1] = (select auth.uid())::text);
