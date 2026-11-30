-- Resolve teacher specialty and pedagogical stream independently when
-- classifying groups inserted through the existing automatic join flow.
create or replace function public.sync_student_group_membership_from_message_group()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_group public.message_groups%rowtype;
  v_teacher_id uuid;
  v_category text;
  v_access_type text;
  v_teacher_specialty text;
  v_teacher_stream text;
begin
  if new.role <> 'student' then return new; end if;

  select g.* into v_group
  from public.message_groups g
  where g.id = new.group_id;
  if not found then return new; end if;

  select nullif(btrim(p.teacher_specialty), ''),
         nullif(btrim(p.teaching_stream), '')
    into v_teacher_specialty, v_teacher_stream
  from public.profiles p
  where p.id = coalesce(v_group.teacher_id, v_group.owner_id);

  v_teacher_id := coalesce(
    v_group.teacher_id,
    case when exists (
      select 1 from public.profiles p
      where p.id = v_group.owner_id and p.role = 'teacher'
    ) then v_group.owner_id else null end
  );

  v_category := coalesce(
    v_group.group_category,
    case
      when lower(replace(coalesce(v_teacher_specialty, v_teacher_stream, ''), ' ', ''))
        in ('literary','litteraire','littéraire','literature','lettres') then 'literary'
      when lower(replace(coalesce(v_teacher_specialty, v_teacher_stream, ''), ' ', ''))
        in ('scientific','scientifique','science','sciences') then 'scientific'
      else 'other'
    end
  );

  update public.message_groups
  set teacher_id = v_teacher_id, group_category = v_category
  where id = v_group.id
    and (teacher_id is distinct from v_teacher_id or group_category is distinct from v_category);

  perform pg_advisory_xact_lock(hashtext(new.user_id::text || ':group:' || v_category));

  if v_category in ('literary','scientific') and not exists (
    select 1 from public.student_group_memberships m
    where m.student_id = new.user_id and m.category = v_category
      and m.access_type = 'standard' and m.status = 'active'
  ) then
    v_access_type := 'standard';
  else
    v_access_type := 'extra';
  end if;

  insert into public.student_group_memberships
    (student_id, group_id, category, teacher_id, access_type, status)
  values (new.user_id, new.group_id, v_category, v_teacher_id, v_access_type, 'active')
  on conflict (student_id, group_id) where status = 'active'
  do update set category = excluded.category,
                teacher_id = excluded.teacher_id,
                access_type = excluded.access_type;

  if v_access_type = 'extra' then
    insert into public.extra_group_subscriptions
      (student_id, group_id, teacher_id, amount_xaf, status)
    values (new.user_id, new.group_id, v_teacher_id, 250, 'pending')
    on conflict (student_id, group_id)
    do update set
      teacher_id = excluded.teacher_id,
      amount_xaf = 250,
      status = case
        when public.extra_group_subscriptions.status = 'active'
         and public.extra_group_subscriptions.expires_at > now() then 'active'
        else 'pending' end,
      payment_reference = case
        when public.extra_group_subscriptions.status = 'active'
         and public.extra_group_subscriptions.expires_at > now()
          then public.extra_group_subscriptions.payment_reference else null end,
      starts_at = case
        when public.extra_group_subscriptions.status = 'active'
         and public.extra_group_subscriptions.expires_at > now()
          then public.extra_group_subscriptions.starts_at else null end,
      expires_at = case
        when public.extra_group_subscriptions.status = 'active'
         and public.extra_group_subscriptions.expires_at > now()
          then public.extra_group_subscriptions.expires_at else null end;
  end if;

  return new;
end;
$function$;

revoke all on function public.sync_student_group_membership_from_message_group() from public, anon, authenticated;
