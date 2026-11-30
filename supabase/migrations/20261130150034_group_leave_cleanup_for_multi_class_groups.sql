create or replace function public.cleanup_student_group_membership_after_leave()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_group public.message_groups%rowtype;
  v_teacher_id uuid;
  v_category text;
  v_membership_access_type text;
  v_promote_membership_id uuid;
begin
  if old.role <> 'student' then return old; end if;

  select g.* into v_group
  from public.message_groups g
  where g.id = old.group_id;

  v_teacher_id := coalesce(v_group.teacher_id, v_group.owner_id);
  v_category := coalesce(v_group.group_category, 'other');

  select m.access_type into v_membership_access_type
  from public.student_group_memberships m
  where m.student_id = old.user_id and m.group_id = old.group_id
  order by m.created_at desc
  limit 1;

  delete from public.student_group_memberships
  where student_id = old.user_id and group_id = old.group_id;

  update public.extra_group_subscriptions
  set status = 'cancelled'
  where student_id = old.user_id
    and group_id = old.group_id
    and status <> 'cancelled';

  delete from public.teacher_access_memberships tam
  where tam.student_id = old.user_id
    and tam.teacher_id = v_teacher_id
    and not exists (
      select 1
      from public.message_group_members gm
      join public.message_groups g on g.id = gm.group_id
      where gm.user_id = old.user_id
        and gm.role = 'student'
        and coalesce(g.teacher_id, g.owner_id) = v_teacher_id
        and (
          g.class_id = tam.class_id
          or exists (
            select 1 from public.message_group_classrooms gc
            where gc.group_id = g.id and gc.class_id = tam.class_id
          )
        )
    );

  delete from public.teacher_fise_code_memberships tfm
  where tfm.student_id = old.user_id
    and tfm.teacher_id = v_teacher_id
    and not exists (
      select 1
      from public.message_group_members gm
      join public.message_groups g on g.id = gm.group_id
      where gm.user_id = old.user_id
        and gm.role = 'student'
        and coalesce(g.teacher_id, g.owner_id) = v_teacher_id
        and (
          g.class_id = tfm.class_id
          or exists (
            select 1 from public.message_group_classrooms gc
            where gc.group_id = g.id and gc.class_id = tfm.class_id
          )
        )
    );

  if v_membership_access_type = 'standard'
     and v_category in ('literary','scientific')
     and not exists (
       select 1 from public.student_group_memberships m
       where m.student_id = old.user_id
         and m.category = v_category
         and m.access_type = 'standard'
         and m.status = 'active'
     ) then
    select m.id into v_promote_membership_id
    from public.student_group_memberships m
    join public.message_group_members gm
      on gm.group_id = m.group_id and gm.user_id = m.student_id and gm.role = 'student'
    where m.student_id = old.user_id
      and m.category = v_category
      and m.access_type = 'extra'
      and m.status = 'active'
    order by gm.joined_at, m.created_at, m.group_id
    limit 1
    for update of m;

    if v_promote_membership_id is not null then
      update public.student_group_memberships
      set access_type = 'standard',
          effective_until = null,
          replaced_at = null
      where id = v_promote_membership_id;
    end if;
  end if;

  return old;
end;
$function$;

revoke all on function public.cleanup_student_group_membership_after_leave() from public, anon, authenticated;
