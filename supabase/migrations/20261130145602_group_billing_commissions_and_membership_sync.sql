-- Synchronise server-side group memberships and Premium renewal commissions.
-- The existing automatic teacher/class group selection remains unchanged.

alter table public.payment_orders
  add column if not exists extra_group_count integer not null default 0,
  add column if not exists extra_group_snapshot jsonb not null default '[]'::jsonb;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.payment_orders'::regclass
      and conname = 'payment_orders_extra_group_count_nonnegative'
  ) then
    alter table public.payment_orders
      add constraint payment_orders_extra_group_count_nonnegative
      check (extra_group_count >= 0);
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.payment_orders'::regclass
      and conname = 'payment_orders_extra_group_snapshot_array'
  ) then
    alter table public.payment_orders
      add constraint payment_orders_extra_group_snapshot_array
      check (jsonb_typeof(extra_group_snapshot) = 'array');
  end if;
end $$;

alter table public.extra_group_subscriptions
  drop constraint if exists extra_group_subscriptions_payment_reference_key;

create unique index if not exists extra_group_subscriptions_student_group_uidx
  on public.extra_group_subscriptions(student_id, group_id);

create unique index if not exists extra_group_subscriptions_payment_reference_group_uidx
  on public.extra_group_subscriptions(payment_reference, group_id)
  where payment_reference is not null;

update public.message_groups g
set teacher_id = coalesce(g.teacher_id, case when p.role = 'teacher' then g.owner_id else null end),
    group_category = coalesce(
      g.group_category,
      case
        when lower(replace(coalesce(p.teacher_specialty, p.teaching_stream, ''), ' ', ''))
          in ('literary','litteraire','littéraire','literature','lettres') then 'literary'
        when lower(replace(coalesce(p.teacher_specialty, p.teaching_stream, ''), ' ', ''))
          in ('scientific','scientifique','science','sciences') then 'scientific'
        else 'other'
      end
    )
from public.profiles p
where p.id = g.owner_id
  and (g.teacher_id is null or g.group_category is null);

with ranked as (
  select
    mgm.user_id as student_id,
    mgm.group_id,
    coalesce(g.group_category, 'other') as category,
    coalesce(g.teacher_id, g.owner_id) as teacher_id,
    mgm.joined_at,
    row_number() over (
      partition by mgm.user_id, coalesce(g.group_category, 'other')
      order by mgm.joined_at, g.created_at, g.id
    ) as category_rank
  from public.message_group_members mgm
  join public.message_groups g on g.id = mgm.group_id
  where mgm.role = 'student'
)
insert into public.student_group_memberships
  (student_id, group_id, category, teacher_id, access_type, status, effective_from)
select
  r.student_id,
  r.group_id,
  r.category,
  r.teacher_id,
  case when r.category in ('literary','scientific') and r.category_rank = 1 then 'standard' else 'extra' end,
  'active',
  coalesce(r.joined_at, now())
from ranked r
on conflict do nothing;

insert into public.extra_group_subscriptions
  (student_id, group_id, teacher_id, amount_xaf, status)
select m.student_id, m.group_id, m.teacher_id, 250, 'pending'
from public.student_group_memberships m
where m.access_type = 'extra' and m.status = 'active'
on conflict (student_id, group_id) do nothing;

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
  if new.role <> 'student' then
    return new;
  end if;

  select g.* into v_group
  from public.message_groups g
  where g.id = new.group_id;

  if not found then
    return new;
  end if;

  select nullif(btrim(p.teacher_specialty), ''),
         nullif(btrim(p.teaching_stream), '')
    into v_teacher_specialty, v_teacher_stream
  from public.profiles p
  where p.id = coalesce(v_group.teacher_id, v_group.owner_id);

  v_teacher_id := coalesce(
    v_group.teacher_id,
    case
      when exists (
        select 1 from public.profiles p
        where p.id = v_group.owner_id and p.role = 'teacher'
      ) then v_group.owner_id
      else null
    end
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
  set teacher_id = v_teacher_id,
      group_category = v_category
  where id = v_group.id
    and (teacher_id is distinct from v_teacher_id or group_category is distinct from v_category);

  perform pg_advisory_xact_lock(hashtext(new.user_id::text || ':group:' || v_category));

  if v_category in ('literary','scientific')
     and not exists (
       select 1
       from public.student_group_memberships m
       where m.student_id = new.user_id
         and m.category = v_category
         and m.access_type = 'standard'
         and m.status = 'active'
     ) then
    v_access_type := 'standard';
  else
    v_access_type := 'extra';
  end if;

  insert into public.student_group_memberships
    (student_id, group_id, category, teacher_id, access_type, status)
  values
    (new.user_id, new.group_id, v_category, v_teacher_id, v_access_type, 'active')
  on conflict (student_id, group_id) where status = 'active'
  do update set
    category = excluded.category,
    teacher_id = excluded.teacher_id,
    access_type = excluded.access_type;

  if v_access_type = 'extra' then
    insert into public.extra_group_subscriptions
      (student_id, group_id, teacher_id, amount_xaf, status)
    values
      (new.user_id, new.group_id, v_teacher_id, 250, 'pending')
    on conflict (student_id, group_id)
    do update set
      teacher_id = excluded.teacher_id,
      amount_xaf = 250,
      status = case
        when public.extra_group_subscriptions.status = 'active'
          and public.extra_group_subscriptions.expires_at > now()
          then 'active'
        else 'pending'
      end,
      payment_reference = case
        when public.extra_group_subscriptions.status = 'active'
          and public.extra_group_subscriptions.expires_at > now()
          then public.extra_group_subscriptions.payment_reference
        else null
      end,
      starts_at = case
        when public.extra_group_subscriptions.status = 'active'
          and public.extra_group_subscriptions.expires_at > now()
          then public.extra_group_subscriptions.starts_at
        else null
      end,
      expires_at = case
        when public.extra_group_subscriptions.status = 'active'
          and public.extra_group_subscriptions.expires_at > now()
          then public.extra_group_subscriptions.expires_at
        else null
      end;
  end if;

  return new;
end;
$function$;

revoke all on function public.sync_student_group_membership_from_message_group() from public, anon, authenticated;

drop trigger if exists sync_student_group_membership_after_insert on public.message_group_members;
create trigger sync_student_group_membership_after_insert
after insert on public.message_group_members
for each row
execute function public.sync_student_group_membership_from_message_group();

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
  v_class_id uuid;
  v_membership_access_type text;
  v_promote_membership_id uuid;
begin
  if old.role <> 'student' then
    return old;
  end if;

  select g.* into v_group
  from public.message_groups g
  where g.id = old.group_id;

  v_teacher_id := coalesce(v_group.teacher_id, v_group.owner_id);
  v_category := coalesce(v_group.group_category, 'other');
  v_class_id := v_group.class_id;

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

  if v_teacher_id is not null and v_class_id is not null
     and not exists (
       select 1
       from public.message_group_members gm
       join public.message_groups g on g.id = gm.group_id
       where gm.user_id = old.user_id
         and gm.role = 'student'
         and coalesce(g.teacher_id, g.owner_id) = v_teacher_id
         and (
           g.class_id = v_class_id
           or exists (
             select 1 from public.message_group_classrooms gc
             where gc.group_id = g.id and gc.class_id = v_class_id
           )
         )
     ) then
    delete from public.teacher_access_memberships
    where student_id = old.user_id
      and teacher_id = v_teacher_id
      and class_id = v_class_id;

    delete from public.teacher_fise_code_memberships
    where student_id = old.user_id
      and teacher_id = v_teacher_id
      and class_id = v_class_id;
  end if;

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

drop trigger if exists cleanup_student_group_membership_after_delete on public.message_group_members;
create trigger cleanup_student_group_membership_after_delete
after delete on public.message_group_members
for each row
execute function public.cleanup_student_group_membership_after_leave();

create or replace function public.get_my_premium_checkout_quote()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $function$
declare
  v_user uuid := auth.uid();
  v_count integer;
begin
  if v_user is null or not exists (
    select 1 from public.profiles p where p.id = v_user and p.role = 'student'
  ) then
    raise exception 'Only authenticated students can request a Premium quote';
  end if;

  select count(*)::integer into v_count
  from public.student_group_memberships m
  join public.message_group_members gm
    on gm.group_id = m.group_id
   and gm.user_id = m.student_id
   and gm.role = 'student'
  left join public.extra_group_subscriptions s
    on s.student_id = m.student_id and s.group_id = m.group_id
  where m.student_id = v_user
    and m.access_type = 'extra'
    and m.status = 'active'
    and coalesce(s.status, 'pending') <> 'cancelled';

  return jsonb_build_object(
    'base_amount_xaf', public.premium_price_xaf(),
    'extra_group_count', v_count,
    'extra_amount_xaf', v_count * 250,
    'amount_xaf', public.premium_price_xaf() + v_count * 250,
    'currency', 'XAF'
  );
end;
$function$;

revoke all on function public.get_my_premium_checkout_quote() from public, anon;
grant execute on function public.get_my_premium_checkout_quote() to authenticated;

create or replace function public.activate_student_premium(
  p_user_id uuid,
  p_payment_order_id uuid,
  p_duration_days integer default 30
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_subscription_id uuid;
  v_class_id uuid;
  v_expected_amount bigint;
begin
  if p_duration_days <= 0 then raise exception 'Invalid subscription duration'; end if;
  if not exists (select 1 from public.profiles where id = p_user_id and role = 'student') then
    raise exception 'User is not a student';
  end if;

  select
    po.related_class_id,
    public.premium_price_xaf() + coalesce(po.extra_group_count, 0) * 250
  into v_class_id, v_expected_amount
  from public.payment_orders po
  where po.id = p_payment_order_id
    and po.user_id = p_user_id
    and po.status = 'SUCCESS'
    and po.amount = public.premium_price_xaf() + coalesce(po.extra_group_count, 0) * 250
    and po.currency = 'XAF'
    and jsonb_array_length(coalesce(po.extra_group_snapshot, '[]'::jsonb)) = coalesce(po.extra_group_count, 0)
  for update;

  if not found or v_class_id is null then
    raise exception 'A successful Premium payment linked to a classroom is required';
  end if;

  select s.id into v_subscription_id
  from public.student_subscriptions s
  where s.payment_order_id = p_payment_order_id
  limit 1;
  if v_subscription_id is not null then return v_subscription_id; end if;

  select s.id into v_subscription_id
  from public.student_subscriptions s
  where s.user_id = p_user_id
    and s.class_id = v_class_id
    and s.plan = 'premium'
    and s.status = 'active'
  order by s.expires_at desc nulls last
  limit 1
  for update;

  if v_subscription_id is not null then
    update public.student_subscriptions
    set expires_at = greatest(coalesce(expires_at, now()), now()) + make_interval(days => p_duration_days),
        payment_order_id = p_payment_order_id,
        updated_at = now()
    where id = v_subscription_id;
  else
    insert into public.student_subscriptions
      (user_id, class_id, plan, status, starts_at, expires_at, payment_order_id)
    values
      (p_user_id, v_class_id, 'premium', 'active', now(),
       now() + make_interval(days => p_duration_days), p_payment_order_id)
    returning id into v_subscription_id;
  end if;

  update public.profiles
  set subscription_plan = case
    when exists (
      select 1 from public.class_students cs
      where cs.student_id = p_user_id and cs.class_id = v_class_id and cs.is_active
    ) then 'premium'
    else subscription_plan
  end
  where id = p_user_id and role = 'student';

  return v_subscription_id;
end;
$function$;

create or replace function public.finalize_notchpay_payment(
  p_reference text,
  p_provider_transaction_id text default null,
  p_paid_amount bigint default null,
  p_paid_currency text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_order public.payment_orders%rowtype;
  v_subscription_id uuid;
  v_subscription_expiry timestamptz;
  v_admin_id uuid;
  v_science uuid;
  v_literary uuid;
  v_science_amount bigint := 0;
  v_literary_amount bigint := 0;
  v_base_admin_amount bigint := 0;
  v_extra_admin_amount bigint := 0;
  v_admin_amount bigint := 0;
  v_extra_count integer := 0;
  v_extra_teacher_amount bigint := 0;
  v_teacher_commission_total bigint := 0;
  v_expected_amount bigint := 0;
  v_teacher_status text;
  v_payout record;
  v_extra record;
begin
  select * into v_order
  from public.payment_orders
  where reference = trim(p_reference)
  for update;

  if not found then raise exception 'Payment order not found'; end if;

  if v_order.processed_at is not null then
    return jsonb_build_object(
      'success', true,
      'already_processed', true,
      'payment_order_id', v_order.id,
      'user_id', v_order.user_id
    );
  end if;

  v_extra_count := coalesce(v_order.extra_group_count, 0);
  if jsonb_typeof(coalesce(v_order.extra_group_snapshot, '[]'::jsonb)) <> 'array'
     or jsonb_array_length(coalesce(v_order.extra_group_snapshot, '[]'::jsonb)) <> v_extra_count then
    raise exception 'Invalid extra group snapshot';
  end if;

  v_expected_amount := public.premium_price_xaf() + v_extra_count * 250;
  if v_order.amount <> v_expected_amount or upper(v_order.currency) <> 'XAF' then
    raise exception 'Invalid Premium order amount/currency';
  end if;

  if p_paid_amount is null
     or p_paid_amount <> v_order.amount
     or upper(coalesce(p_paid_currency, '')) <> 'XAF' then
    update public.payment_orders
      set status = 'FAILED',
          failure_reason = 'amount_or_currency_mismatch',
          updated_at = now()
    where id = v_order.id;
    raise exception 'Paid amount does not match Premium order';
  end if;

  select id into v_admin_id
  from public.profiles
  where role = 'admin'
  order by created_at asc
  limit 1;

  select teacher_id into v_science
  from public.student_group_memberships
  where student_id = v_order.user_id
    and category = 'scientific'
    and access_type = 'standard'
    and status = 'active'
    and effective_from <= now()
    and (effective_until is null or effective_until > now())
  order by effective_from desc
  limit 1;

  select teacher_id into v_literary
  from public.student_group_memberships
  where student_id = v_order.user_id
    and category = 'literary'
    and access_type = 'standard'
    and status = 'active'
    and effective_from <= now()
    and (effective_until is null or effective_until > now())
  order by effective_from desc
  limit 1;

  v_science_amount := case when v_science is not null then 200 else 0 end;
  v_literary_amount := case
    when v_literary is not null and v_literary is distinct from v_science then 200
    else 0
  end;
  v_base_admin_amount := public.premium_price_xaf() - v_science_amount - v_literary_amount;
  v_extra_admin_amount := v_extra_count * 50;
  v_admin_amount := v_base_admin_amount + v_extra_admin_amount;
  v_extra_teacher_amount := v_extra_count * 200;
  v_teacher_commission_total := v_science_amount + v_literary_amount + v_extra_teacher_amount;

  update public.payment_orders
  set status = 'SUCCESS',
      provider_transaction_id = coalesce(p_provider_transaction_id, provider_transaction_id),
      paid_at = coalesce(paid_at, now()),
      scientific_teacher_id = v_science,
      literary_teacher_id = v_literary,
      science_teacher_id = v_science,
      science_commission_xaf = v_science_amount,
      scientific_commission_xaf = v_science_amount,
      literary_commission_xaf = v_literary_amount,
      teacher_commission_xaf = v_teacher_commission_total,
      platform_revenue_xaf = v_admin_amount,
      processed_at = now(),
      updated_at = now()
  where id = v_order.id;

  v_subscription_id := public.activate_student_premium(v_order.user_id, v_order.id, 30);

  select s.expires_at into v_subscription_expiry
  from public.student_subscriptions s
  where s.id = v_subscription_id;

  for v_extra in
    select
      (item.value ->> 'group_id')::uuid as group_id,
      (item.value ->> 'teacher_id')::uuid as teacher_id
    from jsonb_array_elements(v_order.extra_group_snapshot) as item(value)
  loop
    if exists (
      select 1 from public.message_group_members gm
      where gm.group_id = v_extra.group_id
        and gm.user_id = v_order.user_id
        and gm.role = 'student'
    ) then
      insert into public.extra_group_subscriptions
        (student_id, group_id, teacher_id, payment_reference, amount_xaf, status, starts_at, expires_at)
      values
        (v_order.user_id, v_extra.group_id, v_extra.teacher_id, v_order.reference, 250, 'active', now(), v_subscription_expiry)
      on conflict (student_id, group_id)
      do update set
        teacher_id = excluded.teacher_id,
        payment_reference = excluded.payment_reference,
        amount_xaf = 250,
        status = 'active',
        starts_at = now(),
        expires_at = excluded.expires_at;

      update public.student_group_memberships
      set effective_until = v_subscription_expiry
      where student_id = v_order.user_id
        and group_id = v_extra.group_id
        and access_type = 'extra'
        and status = 'active';
    end if;
  end loop;

  for v_payout in
    select
      p.teacher_id,
      sum(p.base_amount)::bigint as base_amount,
      sum(p.extra_amount)::bigint as extra_amount
    from (
      select v_science as teacher_id, v_science_amount::bigint as base_amount, 0::bigint as extra_amount
      union all
      select v_literary, v_literary_amount::bigint, 0::bigint
      union all
      select (item.value ->> 'teacher_id')::uuid, 0::bigint, 200::bigint
      from jsonb_array_elements(v_order.extra_group_snapshot) as item(value)
    ) p
    where p.teacher_id is not null
    group by p.teacher_id
  loop
    select case when coalesce(c.compliant, false) then 'available' else 'held' end
      into v_teacher_status
    from public.teacher_compliance_status c
    where c.teacher_id = v_payout.teacher_id;
    v_teacher_status := coalesce(v_teacher_status, 'held');

    if v_payout.base_amount > 0 then
      insert into public.wallet_ledger
        (owner_id, owner_type, entry_type, amount_xaf, currency, payment_reference, status, available_at, description, metadata)
      values
        (v_payout.teacher_id, 'teacher', 'premium_commission', v_payout.base_amount, 'XAF',
         v_order.reference, v_teacher_status,
         case when v_teacher_status = 'available' then now() else null end,
         'Commission Premium — groupe de base',
         jsonb_build_object('payment_order_id', v_order.id, 'student_id', v_order.user_id, 'kind', 'base'))
      on conflict do nothing;
    end if;

    if v_payout.extra_amount > 0 then
      insert into public.wallet_ledger
        (owner_id, owner_type, entry_type, amount_xaf, currency, payment_reference, status, available_at, description, metadata)
      values
        (v_payout.teacher_id, 'teacher', 'extra_group_commission', v_payout.extra_amount, 'XAF',
         v_order.reference, v_teacher_status,
         case when v_teacher_status = 'available' then now() else null end,
         'Commission Premium — groupes supplémentaires',
         jsonb_build_object(
           'payment_order_id', v_order.id,
           'student_id', v_order.user_id,
           'group_ids', (
             select coalesce(jsonb_agg(item.value ->> 'group_id'), '[]'::jsonb)
             from jsonb_array_elements(v_order.extra_group_snapshot) as item(value)
             where (item.value ->> 'teacher_id')::uuid = v_payout.teacher_id
           )
         ))
      on conflict do nothing;
    end if;

    insert into public.teacher_wallets(teacher_id, balance_xaf)
    values (v_payout.teacher_id, 0)
    on conflict (teacher_id) do nothing;

    insert into public.teacher_wallet_transactions
      (teacher_id, payment_order_id, amount_xaf, type, stream)
    values (
      v_payout.teacher_id,
      v_order.id,
      v_payout.base_amount + v_payout.extra_amount,
      'commission',
      case
        when v_payout.base_amount > 0 and v_payout.extra_amount > 0 then 'mixed'
        when v_payout.extra_amount > 0 then 'extra'
        when v_science = v_payout.teacher_id then 'scientific'
        else 'literary'
      end
    )
    on conflict (payment_order_id, teacher_id) do nothing;

    if found then
      update public.teacher_wallets
      set balance_xaf = balance_xaf + v_payout.base_amount + v_payout.extra_amount,
          updated_at = now()
      where teacher_id = v_payout.teacher_id;
    end if;
  end loop;

  if v_admin_id is not null and v_admin_amount > 0 then
    insert into public.wallet_ledger
      (owner_id, owner_type, entry_type, amount_xaf, currency, payment_reference, status, available_at, description, metadata)
    values
      (v_admin_id, 'admin', 'premium_commission', v_admin_amount, 'XAF',
       v_order.reference, 'available', now(),
       'Part administration — Premium et groupes supplémentaires',
       jsonb_build_object(
         'payment_order_id', v_order.id,
         'student_id', v_order.user_id,
         'base_remainder_xaf', v_base_admin_amount,
         'extra_group_commission_xaf', v_extra_admin_amount,
         'extra_group_count', v_extra_count
       ))
    on conflict do nothing;
  end if;

  return jsonb_build_object(
    'success', true,
    'already_processed', false,
    'payment_order_id', v_order.id,
    'user_id', v_order.user_id,
    'subscription_id', v_subscription_id,
    'amount_xaf', v_order.amount,
    'scientific_commission_xaf', v_science_amount,
    'literary_commission_xaf', v_literary_amount,
    'extra_group_count', v_extra_count,
    'extra_group_teacher_commission_xaf', v_extra_teacher_amount,
    'extra_group_admin_commission_xaf', v_extra_admin_amount,
    'admin_remainder_xaf', v_admin_amount
  );
end;
$function$;

revoke all on function public.finalize_notchpay_payment(text,text,bigint,text) from public, anon, authenticated;
grant execute on function public.finalize_notchpay_payment(text,text,bigint,text) to service_role;
revoke all on function public.activate_student_premium(uuid,uuid,integer) from public, anon, authenticated;
grant execute on function public.activate_student_premium(uuid,uuid,integer) to service_role;
