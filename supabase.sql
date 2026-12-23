-- Партнёры Елены: таблица пользователя и политика доступа
create table if not exists public.app_data (
  user_id uuid primary key references auth.users(id) on delete cascade,
  data jsonb not null default '{"partners":[],"history":[]}'::jsonb,
  updated_at timestamptz not null default now()
);

alter table public.app_data enable row level security;
drop policy if exists "Users can read own app data" on public.app_data;
create policy "Users can read own app data" on public.app_data for select using (auth.uid() = user_id);
drop policy if exists "Users can insert own app data" on public.app_data;
create policy "Users can insert own app data" on public.app_data for insert with check (auth.uid() = user_id);
drop policy if exists "Users can update own app data" on public.app_data;
create policy "Users can update own app data" on public.app_data for update using (auth.uid() = user_id) with check (auth.uid() = user_id);

-- Удаляет текст/оплату, если конкретное поле не менялось более 8 суток.
-- Названия партнёров и строки таблиц остаются.
create or replace function public.cleanup_expired_partner_data()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  rec record;
  v_data jsonb;
  v_partners jsonb;
  v_partner jsonb;
  v_rows jsonb;
  v_row jsonb;
  v_history jsonb;
  p_idx integer;
  r_idx integer;
  d_idx integer;
  stamp_text text;
  stamp_value timestamptz;
begin
  for rec in select user_id, data from public.app_data loop
    v_data := rec.data;
    v_partners := coalesce(v_data->'partners', '[]'::jsonb);
    if jsonb_typeof(v_partners) = 'array' and jsonb_array_length(v_partners) > 0 then
      for p_idx in 0..jsonb_array_length(v_partners)-1 loop
        v_partner := v_partners->p_idx;
        v_rows := coalesce(v_partner->'rows', '[]'::jsonb);
        if jsonb_typeof(v_rows) = 'array' and jsonb_array_length(v_rows) > 0 then
          for r_idx in 0..jsonb_array_length(v_rows)-1 loop
            v_row := v_rows->r_idx;
            for d_idx in 0..6 loop
              stamp_text := v_row->'cellUpdatedAt'->>d_idx;
              if coalesce(v_row->'cells'->>d_idx, '') <> '' and stamp_text is not null then
                begin stamp_value := stamp_text::timestamptz; exception when others then stamp_value := null; end;
                if stamp_value is not null and stamp_value < now() - interval '8 days' then
                  v_row := jsonb_set(v_row, array['cells',d_idx::text], '""'::jsonb, true);
                  v_row := jsonb_set(v_row, array['cellUpdatedAt',d_idx::text], 'null'::jsonb, true);
                end if;
              end if;
              stamp_text := v_row->'paymentUpdatedAt'->>d_idx;
              if coalesce(v_row->'payments'->>d_idx, '') <> '' and stamp_text is not null then
                begin stamp_value := stamp_text::timestamptz; exception when others then stamp_value := null; end;
                if stamp_value is not null and stamp_value < now() - interval '8 days' then
                  v_row := jsonb_set(v_row, array['payments',d_idx::text], '""'::jsonb, true);
                  v_row := jsonb_set(v_row, array['paymentUpdatedAt',d_idx::text], 'null'::jsonb, true);
                end if;
              end if;
            end loop;
            stamp_text := v_row->>'unassignedPayUpdatedAt';
            if coalesce(v_row->>'unassignedPay','') <> '' and stamp_text is not null then
              begin stamp_value := stamp_text::timestamptz; exception when others then stamp_value := null; end;
              if stamp_value is not null and stamp_value < now() - interval '8 days' then
                v_row := jsonb_set(v_row, '{unassignedPay}', '""'::jsonb, true);
                v_row := jsonb_set(v_row, '{unassignedPayUpdatedAt}', 'null'::jsonb, true);
              end if;
            end if;
            v_rows := jsonb_set(v_rows, array[r_idx::text], v_row, true);
          end loop;
        end if;
        v_partner := jsonb_set(v_partner, '{rows}', v_rows, true);
        v_partners := jsonb_set(v_partners, array[p_idx::text], v_partner, true);
      end loop;
    end if;
    v_data := jsonb_set(v_data, '{partners}', v_partners, true);

    -- История тоже хранится не дольше 8 суток.
    v_history := coalesce(v_data->'history', '[]'::jsonb);
    if jsonb_typeof(v_history) = 'array' then
      select coalesce(jsonb_agg(h.value), '[]'::jsonb) into v_history
      from jsonb_array_elements(v_history) as h(value)
      where h.value->>'at' is null
         or (h.value->>'at')::timestamptz >= now() - interval '8 days';
      v_data := jsonb_set(v_data, '{history}', v_history, true);
    end if;
    update public.app_data set data = v_data where user_id = rec.user_id;
  end loop;
end;
$$;

-- Включаем ежедневную автоматическую очистку (в 03:00 UTC).
create extension if not exists pg_cron with schema extensions;
do $$
declare old_job record;
begin
  for old_job in select jobid from cron.job where jobname = 'partners-elena-cleanup-8-days' loop
    perform cron.unschedule(old_job.jobid);
  end loop;
  perform cron.schedule('partners-elena-cleanup-8-days', '0 3 * * *', 'select public.cleanup_expired_partner_data();');
end $$;
