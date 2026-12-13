-- Ready for many users and properties on the free Supabase tier (owner request 2026-12-13).
--
-- 1. Cleaner figures (completed count, client rating) are aggregated here in one query. st-api
--    used to read every finished cleaning on each Team or profile screen.
-- 2. New-cleaning and urgent-cleaning notifications go only to cleaners who can take the job:
--    right zone (or no zone preference), not marked off that day, under their daily limit, at most
--    40 (80 when urgent), those who said they work that day first. Before, every active cleaner was
--    notified about every cleaning.
-- 3. Indexes for foreign keys the advisor reported.
-- 4. Tables from the first prototype (profiles, organizations, cleanings, ...) are unused by the
--    app. They move to schema legacy_archive, out of the public API, and the auth trigger that kept
--    filling profiles is dropped. Nothing is deleted.

create or replace function public.st_cleaner_figures(p_cleaner_id bigint default null)
returns table(cleaner_id bigint, completed bigint, rating numeric, rated_of bigint)
language sql stable security definer set search_path = public, pg_temp as $$
  with done as (
    select assigned_cleaner_id as cleaner_id, count(*) as completed
      from st_jobs where status = 'COMPLETED' and assigned_cleaner_id is not null
       and (p_cleaner_id is null or assigned_cleaner_id = p_cleaner_id)
     group by assigned_cleaner_id
  ), rated as (
    select f.cleaner_id, round(avg(f.rating)::numeric, 1) as rating, count(*) as rated_of
      from st_job_feedback f where f.cleaner_id is not null and f.rating > 0
       and (p_cleaner_id is null or f.cleaner_id = p_cleaner_id)
     group by f.cleaner_id
  )
  select coalesce(d.cleaner_id, r.cleaner_id), coalesce(d.completed, 0), r.rating, coalesce(r.rated_of, 0)
    from done d full join rated r on r.cleaner_id = d.cleaner_id;
$$;
revoke all on function public.st_cleaner_figures(bigint) from public, anon, authenticated;
grant execute on function public.st_cleaner_figures(bigint) to service_role;

-- Users of the cleaners worth telling about a cleaning.
create or replace function public.st_matching_cleaners(p_job_id bigint, p_limit integer default 40)
returns table(user_id bigint)
language sql stable security definer set search_path = public, pg_temp as $$
  with job as (
    select j.id, j.service_date, coalesce(o.zone, '') as zone from st_jobs j join st_objects o on o.id = j.object_id where j.id = p_job_id
  ), candidates as (
    select cl.user_id, a.online as said_online,
      (select count(*) from st_jobs x where x.assigned_cleaner_id = cl.id and x.service_date = job.service_date
         and x.status not in ('CANCELLED','EXPIRED')) as day_jobs,
      cl.max_jobs_day, cl.id
    from job
    join st_cleaners cl on cl.active
    join st_users cu on cu.id = cl.user_id and cu.active
    left join st_cleaner_availability a on a.cleaner_id = cl.id and a.service_date = job.service_date
    where coalesce(a.online, true)
      and (jsonb_array_length(coalesce(cl.preferred_zones, '[]'::jsonb)) = 0
           or exists (select 1 from jsonb_array_elements_text(cl.preferred_zones) z
                       where z.value <> '' and (job.zone ilike '%' || z.value || '%' or z.value ilike '%' || job.zone || '%')))
  )
  select user_id from candidates
   where day_jobs < coalesce(max_jobs_day, 5)
   order by (said_online is true) desc, day_jobs, id
   limit greatest(1, least(coalesce(p_limit, 40), 200));
$$;
revoke all on function public.st_matching_cleaners(bigint, integer) from public, anon, authenticated;
grant execute on function public.st_matching_cleaners(bigint, integer) to service_role;

create or replace function public.st_create_job(p_actor_id bigint,p_body jsonb) returns public.st_jobs
language plpgsql security definer set search_path=public,pg_temp as $$
declare
 u st_users%rowtype;o st_objects%rowtype;j st_jobs%rowtype;
 d date;start_at time;end_at time;duration integer;is_client boolean;
begin
 select * into strict u from st_users where id=p_actor_id and active;
 if u.role not in ('ADMIN','OPERATIONS_MANAGER','OWNER','PROPERTY_MANAGER') then raise exception 'Forbidden';end if;
 select * into o from st_objects where id=(p_body->>'objectId')::bigint and active and approval_status='APPROVED';
 if not found then raise exception 'Property is not approved for booking';end if;
 is_client:=u.role in ('OWNER','PROPERTY_MANAGER');
 if is_client and not exists(select 1 from st_client_accounts ca where ca.user_id=u.id and
   ((u.role='OWNER' and ca.id=o.client_id) or (u.role='PROPERTY_MANAGER' and exists(select 1 from st_manager_properties mp where mp.manager_client_id=ca.id and mp.object_id=o.id)))) then raise exception 'Forbidden';end if;
 d:=(p_body->>'serviceDate')::date;
 if d is null or d<(now() at time zone 'Europe/Bratislava')::date or d>(now() at time zone 'Europe/Bratislava')::date+366 then raise exception 'Invalid service date';end if;
 start_at:=coalesce(nullif(p_body->>'earliestStart','')::time,nullif(p_body->>'plannedStart','')::time,o.checkout_time);
 end_at:=coalesce(nullif(p_body->>'deadline','')::time,o.deadline_time);
 duration:=case when is_client then o.duration_minutes else coalesce((p_body->>'durationMinutes')::int,o.duration_minutes) end;
 if duration<15 or duration>1440 or start_at>=end_at or d+start_at+make_interval(mins=>duration)>d+end_at then raise exception 'The window is too short for this cleaning (% min)',duration;end if;
 if d=(now() at time zone 'Europe/Bratislava')::date and (now() at time zone 'Europe/Bratislava')::time+make_interval(mins=>duration)>end_at then raise exception 'Not enough time left today for this window';end if;
 perform pg_advisory_xact_lock(hashtext(d::text));
 -- Two cleanings on one day are allowed (check-out, check-in, check-out); their windows may not overlap.
 if exists(select 1 from st_jobs where object_id=o.id and service_date=d and status not in ('CANCELLED','EXPIRED') and earliest_start<end_at and deadline>start_at) then raise exception 'Another cleaning at this property overlaps this time window';end if;
 insert into st_jobs(object_id,client_id,service_date,earliest_start,deadline,duration_minutes,payout,client_price,bonus,planned_start,eta,booking_source,created_by_user_id,status,marketplace_visible,client_note)
 values(o.id,o.client_id,d,start_at,end_at,duration,
   case when is_client or u.role='OPERATIONS_MANAGER' then o.payout else coalesce((p_body->>'payout')::numeric,o.payout) end,
   case when is_client or u.role='OPERATIONS_MANAGER' then o.client_price else coalesce((p_body->>'clientPrice')::numeric,o.client_price) end,
   case when is_client then 0 else greatest(0,coalesce((p_body->>'bonus')::numeric,0)) end,
   null,null,case when is_client then 'CLIENT' else 'ADMIN' end,u.id,'UNASSIGNED',
   case when is_client then true else coalesce((p_body->>'marketplaceVisible')::boolean,true) end,
   nullif(left(btrim(coalesce(p_body->>'note','')),1000),'')) returning * into j;
 if j.payout<0 or j.client_price<0 then raise exception 'Negative amount is not allowed';end if;
 insert into st_job_checklist(job_id,checklist_item_id,label,required,photo_required,photo_category,sort_order)
 select j.id,id,label,required,photo_required,photo_category,sort_order from st_checklist_items where object_id=o.id;
 if not found then
   insert into st_job_checklist(job_id,label,required,photo_required,photo_category,sort_order) values
   (j.id,'Complete property instructions',true,false,null,1),(j.id,'Final quality inspection',true,false,null,2),(j.id,'Final proof photo',true,true,'Final',3);
 end if;
 insert into st_job_events(job_id,user_id,event_type,payload_json) values(j.id,u.id,case when is_client then 'CLIENT_BOOKED' else 'JOB_CREATED' end,jsonb_build_object('source',j.booking_source,'window',start_at::text||'-'||end_at::text));
 if j.marketplace_visible then
   -- Only cleaners who can actually take it: right zone, not off that day, under their daily limit.
   insert into st_notifications(user_id,type,title,message)
   select m.user_id,'MARKETPLACE','New cleaning available',o.zone||' · '||to_char(d,'DD.MM')||' '||to_char(start_at,'HH24:MI')||'–'||to_char(end_at,'HH24:MI')
   from st_matching_cleaners(j.id,40) m;
 end if;
 if is_client then perform st_notify_staff('CLIENT_BOOKING','New client booking',o.code||' · '||to_char(d,'DD.MM')||' '||to_char(start_at,'HH24:MI')||'–'||to_char(end_at,'HH24:MI'));end if;
 return j;
end $$;
revoke all on function public.st_create_job(bigint,jsonb) from public,anon,authenticated;
grant execute on function public.st_create_job(bigint,jsonb) to service_role;

create or replace function public.st_dispatch_tick() returns jsonb
language plpgsql security definer set search_path=public,pg_temp as $$
declare n_exp int:=0;n_esc int:=0;n_res int:=0;n_late int:=0;nowl timestamp:=now() at time zone 'Europe/Bratislava';
 esc_h int:=coalesce((select value_json::text::int from st_settings where setting_key='managerEscalationHours'),24);
 res_h int:=coalesce((select value_json::text::int from st_settings where setting_key='rescueHours'),3);
 r record;
begin
 for r in select j.id,o.code from st_jobs j join st_objects o on o.id=j.object_id
   where j.status in ('UNASSIGNED','OFFERED','AT_RISK','RESCUE') and j.service_date+j.deadline<nowl for update of j skip locked loop
   update st_jobs set status='EXPIRED',marketplace_visible=false,expired_at=now() where id=r.id;
   insert into st_job_events(job_id,event_type,payload_json) values(r.id,'EXPIRED','{}'::jsonb);
   perform st_notify_staff('EXPIRED','Cleaning expired without a cleaner',r.code||' · #'||r.id);n_exp:=n_exp+1;
 end loop;
 for r in select j.id,o.code from st_jobs j join st_objects o on o.id=j.object_id
   where j.status='UNASSIGNED' and j.assigned_cleaner_id is null and j.rescue_state='NONE' and j.service_date+j.earliest_start<=nowl+make_interval(hours=>res_h) for update of j skip locked loop
   update st_jobs set status='RESCUE',rescue_state='ACTIVE',marketplace_visible=true where id=r.id;
   insert into st_job_events(job_id,event_type,payload_json) values(r.id,'RESCUE_OPENED',jsonb_build_object('automatic',true));
   perform st_notify_staff('RESCUE','Rescue opened automatically',r.code||' · #'||r.id);
   insert into st_notifications(user_id,type,title,message) select m.user_id,'RESCUE','Urgent cleaning',r.code from st_matching_cleaners(r.id,80) m;
   n_res:=n_res+1;
 end loop;
 for r in select j.id,o.code from st_jobs j join st_objects o on o.id=j.object_id
   where j.status='UNASSIGNED' and j.assigned_cleaner_id is null and j.escalated_at is null and j.service_date+j.earliest_start<=nowl+make_interval(hours=>esc_h) for update of j skip locked loop
   update st_jobs set escalated_at=now() where id=r.id;
   perform st_notify_staff('ESCALATION','No cleaner yet — assign manually',r.code||' · #'||r.id);n_esc:=n_esc+1;
 end loop;
 -- A cleaner took the job but it is still open after the deadline: tell staff once.
 for r in select j.id,o.code from st_jobs j join st_objects o on o.id=j.object_id
   where j.status in ('ACCEPTED','EN_ROUTE','ARRIVED','CLEANING') and j.overdue_notified_at is null and j.service_date+j.deadline<nowl for update of j skip locked loop
   update st_jobs set overdue_notified_at=now() where id=r.id;
   insert into st_job_events(job_id,event_type,payload_json) values(r.id,'OVERDUE','{}'::jsonb);
   perform st_notify_staff('OVERDUE','Cleaning not finished by the deadline',r.code||' · #'||r.id);n_late:=n_late+1;
 end loop;
 return jsonb_build_object('expired',n_exp,'escalated',n_esc,'rescue',n_res,'overdue',n_late);
end $$;
revoke all on function public.st_dispatch_tick() from public,anon,authenticated;
grant execute on function public.st_dispatch_tick() to service_role;

do $$
declare spec text[];
begin
  foreach spec slice 1 in array array[array['st_account_requests','decided_by_user_id','st_account_requests_decided_by_user_id_fk_idx'],array['st_finance_entry_audit','actor_user_id','st_finance_entry_audit_actor_user_id_fk_idx'],array['st_job_feedback','client_id','st_job_feedback_client_id_fk_idx'],array['st_job_feedback','created_by_user_id','st_job_feedback_created_by_user_id_fk_idx'],array['st_job_feedback','issue_id','st_job_feedback_issue_id_fk_idx'],array['st_jobs','recurring_id','st_jobs_recurring_id_fk_idx'],array['st_jobs','reviewed_by_user_id','st_jobs_reviewed_by_user_id_fk_idx'],array['st_notification_outbox','notification_id','st_notification_outbox_notification_id_fk_idx'],array['st_object_calendars','created_by_user_id','st_object_calendars_created_by_user_id_fk_idx'],array['st_object_photos','created_by','st_object_photos_created_by_fk_idx'],array['st_recurring','created_by_user_id','st_recurring_created_by_user_id_fk_idx'],array['st_recurring','object_id','st_recurring_object_id_fk_idx'],array['st_recurring_runs','recurring_id','st_recurring_runs_recurring_id_fk_idx'],array['st_stays','job_id','st_stays_job_id_fk_idx'],array['st_upload_tickets','actor_id','st_upload_tickets_actor_id_fk_idx'],array['st_upload_tickets','job_id','st_upload_tickets_job_id_fk_idx'],array['st_upload_tickets','photo_id','st_upload_tickets_photo_id_fk_idx']] loop
    if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = spec[1] and column_name = spec[2]) then
      execute format('create index if not exists %I on public.%I(%I)', spec[3], spec[1], spec[2]);
    end if;
  end loop;
end $$;

do $$
declare t text;
begin
  if to_regclass('auth.users') is not null then
    execute 'drop trigger if exists on_auth_user_created on auth.users';
  end if;
  create schema if not exists legacy_archive;
  revoke all on schema legacy_archive from public, anon, authenticated;
  foreach t in array array['profiles','organizations','organization_members','properties','property_access','property_instructions',
                           'cleanings','cleaning_assignments','cleaning_events','cleaning_media','expenses','payouts'] loop
    if to_regclass('public.' || t) is not null then
      execute format('alter table public.%I set schema legacy_archive', t);
      execute format('revoke all on legacy_archive.%I from anon, authenticated', t);
    end if;
  end loop;
end $$;
