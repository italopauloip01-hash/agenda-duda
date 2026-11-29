-- Lembrete de pagamento automático: X horas depois do fim de um atendimento concluído que ficou
-- com valor em aberto, o robô manda a mensagem "Cobrança" (uma vez só). 0 = desligado.
alter table public.perfil add column if not exists cobranca_h integer not null default 5;
alter table public.agendamentos add column if not exists cobranca_auto_em timestamptz;
