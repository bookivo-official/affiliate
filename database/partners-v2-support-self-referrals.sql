-- Support inbox, account-owned replies, and qualifying self-purchases.
alter table bookivo_partners.v2_tickets add column if not exists contact_name text, add column if not exists contact_email text, add column if not exists subject text, add column if not exists reply text, add column if not exists replied_at timestamptz;
alter table bookivo_partners.v2_tickets enable row level security;
create index if not exists v2_tickets_partner_created_idx on bookivo_partners.v2_tickets(partner,created desc);
CREATE OR REPLACE FUNCTION public.bp_v2_guard(code text, buyer uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'bookivo_partners', 'pg_catalog'
AS $function$
declare owner_id uuid; begin
 select partner into owner_id from bookivo_partners.v2_owner(code,true);
 if owner_id is null then raise exception 'Invalid or inactive partner code';end if;
end $function$;

CREATE OR REPLACE FUNCTION bookivo_partners.sync(who uuid)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'bookivo_partners', 'pg_catalog'
AS $function$
declare p partners; r record; n int; pct int;
begin
 select * into strict p from partners where id=who for update;
 -- A confirmed reversal is preserved; do not credit it again.
 update sales s set status='Reversed',reversal_reference=coalesce(s.reversal_reference,'Order no longer paid')
 where s.partner=who and s.status='Qualified' and exists(select from public.bv_orders o where o.id=s.id and o.status<>'paid');
 select count(*) into n from sales where partner=who and status='Qualified';
 for r in
 select o.id,o.paid_at,o.amount buyer_paid,owner.link_id,
 case when count(*)=7 and bool_and(i.book_id=any(array['book-5','book-6','book-8','book-9','book-10','book-11','book-12'])) then least(sum(i.price),77700)::int else sum(i.price)::int end basis,
 jsonb_agg(jsonb_build_object('id',b.id,'title',b.title,'price',i.price,'discount',i.discount) order by b.id) items
 from public.bv_orders o cross join lateral bookivo_partners.v2_owner(o.coupon,false) owner
 join public.bv_order_items i on i.order_id=o.id join public.bv_books b on b.id=i.book_id
 where owner.partner=who and o.status='paid' and o.paid_at is not null and o.created_at>=p.joined
 and i.price>0 and i.discount>0 and i.book_id not like 'audio-%' and i.book_id<>'book-4'
 and not exists(select from sales s where s.id=o.id)
 group by o.id,o.paid_at,o.amount,owner.link_id order by o.paid_at,o.id
 loop
   select case when n>=10 then 40 else greatest(20,coalesce(max(rate),20)) end into pct from boosts
    where claimed=who and claimed_at<=r.paid_at and (rate_days is null or claimed_at+make_interval(days=>rate_days)>r.paid_at);
   insert into sales(id,partner,paid,basis,rate,earned,items,link_id,buyer_paid,status)
   values(r.id,who,r.paid_at,r.basis,pct,ceil(r.basis::numeric*pct/10000)::int,r.items,r.link_id,r.buyer_paid,'Qualified')
   on conflict(id) do nothing; if found then n:=n+1;end if;
 end loop;
end $function$;

CREATE OR REPLACE FUNCTION bookivo_partners.v2_view(who uuid, admin_view boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'bookivo_partners', 'pg_catalog'
AS $function$
declare p partners;u auth.users; cnt int; boost_pct int;boost_end timestamptz;
begin
 if not admin_view and auth.uid() is distinct from who then raise exception 'Sign in to continue';end if;
 select * into p from partners where id=who;if not found then return null;end if;
 select * into u from auth.users where id=who;
 perform sync(who);
 select count(*) into cnt from sales where partner=who and status='Qualified';
 select b.rate,case when b.rate_days is null then null else b.claimed_at+make_interval(days=>b.rate_days) end into boost_pct,boost_end from boosts b where claimed=who and (rate_days is null or claimed_at+make_interval(days=>rate_days)>now()) order by rate desc limit 1;
 return jsonb_build_object('id',p.id,'name',coalesce(p.display_name,(select display_name from public.bv_profiles where id=who),split_part(coalesce(u.email,'Partner'),'@',1)), 'email',u.email,'code',p.code,'verified',u.phone_confirmed_at is not null and nullif(u.phone,'') is not null,'phone',case when admin_view then u.phone when u.phone is not null then '••••••'||right(u.phone,4) else '' end,
 'boost',coalesce(boost_pct,0),'boostUntil',coalesce(extract(epoch from boost_end)*1000,0),'rate',v2_rate(who),'count',cnt,'wallet',wallet(who),
 'links',coalesce((select jsonb_agg(jsonb_build_object('id',l.id,'product',l.book,'label',l.label,'channel',l.channel,'archived',l.archived,'code',coalesce(l.buyer_code,p.code),'created',extract(epoch from l.created)*1000) order by created desc) from links l where partner=who),'[]'::jsonb),
 'visits',coalesce((select jsonb_agg(jsonb_build_object('link',case when link_key='personal' then 'personal' else link_key end,'visitor',visitor_hash,'created',extract(epoch from (day::timestamp at time zone 'Asia/Kolkata'))*1000,'clicks',clicks)) from v2_visits where partner=who and day>=current_date-365),'[]'::jsonb),
 'orders',coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'product',s.items->0->>'id','title',(select string_agg(item->>'title',', ') from jsonb_array_elements(s.items) item),'price',s.basis/100,'subtotal',coalesce((select sum(i.price) from public.bv_order_items i where i.order_id=s.id),s.basis)/100,'buyer',coalesce(s.buyer_paid,(select amount from public.bv_orders where id=s.id))/100,'discount',coalesce((select sum(i.discount) from public.bv_order_items i where i.order_id=s.id),0)/100,'earned',s.earned,'rate',s.rate,'status',case when s.status='Reversed' then 'Refunded' when s.paid>now()-interval '7 days' then 'Pending' else 'Confirmed' end,'paymentConfirmed',s.status='Qualified','created',extract(epoch from s.paid)*1000,'available',extract(epoch from (s.paid+interval '7 days'))*1000,'link',coalesce(s.link_id::text,'personal'),'items',s.items,'reference',s.reversal_reference) order by paid desc) from sales s where partner=who),'[]'::jsonb),
 'payouts',coalesce((select jsonb_agg(jsonb_build_object('id',w.id,'amount',w.amount,'method',w.method,'destination',case when admin_view then w.destination when w.destination is null then 'Email delivery' else left(w.destination,2)||'••••@'||split_part(w.destination,'@',2) end,'created',extract(epoch from w.created)*1000,'status',case when w.state='Paid' then 'Completed' else w.state end,'updated',extract(epoch from coalesce(w.updated_at,w.created))*1000,'reference',case when w.state='Paid' then w.reference else '' end,'reason',case when w.state='Declined' then w.reference else '' end) order by created desc) from payouts w where partner=who),'[]'::jsonb),'tickets',coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'name',t.contact_name,'email',t.contact_email,'subject',t.subject,'message',t.message,'state',t.state,'reply',t.reply,'replied',extract(epoch from t.replied_at)*1000,'created',extract(epoch from t.created)*1000) order by t.created desc) from v2_tickets t where t.partner=who),'[]'::jsonb),'notices','[]'::jsonb);
end $function$;

CREATE OR REPLACE FUNCTION public.bp_v2_portal(action text, args jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'bookivo_partners', 'pg_catalog'
AS $function$
declare who uuid:=auth.uid();p partners;l links;invite boosts;k text;res jsonb;ticket uuid;
begin
 if who is null then raise exception 'Sign in to continue';end if;
 select * into p from partners where id=who;
 if action='join' and p.id is null then
   if args->>'terms' is distinct from 'v2' then raise exception 'Accept the partner terms';end if;
   perform pg_advisory_xact_lock(7345201);
   select * into p from partners where id=who;
   if p.id is null then
     k:=v2_code();insert into partners(id,code,display_name) values(who,k,nullif(left(trim(coalesce(args->>'name','')),70),'')) returning * into p;
   end if;
 end if;
 if p.id is null then return jsonb_build_object('joined',false);end if;
 perform 1 from partners where id=who for update;
 if action='link' then
   if not exists(select from public.bv_books b join public.bv_offers o on o.code='PARTNER_PATTERN' where b.id=args->>'product' and b.active and b.price_paise>0 and b.id not like 'audio-%' and (o.book_ids is null or b.id=any(o.book_ids))) or length(trim(coalesce(args->>'label','')))=0 then raise exception 'Choose an eligible book and campaign label';end if;
   k:=v2_code();insert into links(partner,book,label,terms,channel,buyer_code) values(who,args->>'product',left(trim(args->>'label'),70),'v2',left(coalesce(args->>'channel','Other'),30),k) returning * into l;
 elsif action='edit-link' then
   update links set label=case when nullif(trim(args->>'label'),'') is not null then left(trim(args->>'label'),70) else label end,archived=coalesce((args->>'archived')::boolean,archived)
   where id=(args->>'id')::uuid and partner=who; if not found then raise exception 'Link not found';end if;
 elsif action='profile' then
   if nullif(trim(args->>'name'),'') is null then raise exception 'Enter your display name';end if;
   update partners set display_name=left(trim(args->>'name'),70) where id=who;
 elsif action='boost' then
   select * into invite from boosts where code=upper(trim(args->>'code')) and claimed is null and (expires is null or expires>now()) for update;
   if invite.code is null then raise exception 'Invitation is invalid, expired or already used';end if;
   if invite.rate<=v2_rate(who) then raise exception 'This invitation does not improve your current rate';end if;
   update boosts set claimed=who,claimed_at=now() where code=invite.code;
 elsif action='support' then
   if nullif(trim(args->>'message'),'') is null or nullif(trim(args->>'name'),'') is null or nullif(trim(args->>'subject'),'') is null or coalesce(args->>'email','') !~* '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' or length(args->>'email')>254 then raise exception 'Enter your name, email, subject and query';end if;
   insert into v2_tickets(partner,message,contact_name,contact_email,subject) values(who,left(trim(args->>'message'),500),left(trim(args->>'name'),70),left(lower(trim(args->>'email')),254),left(trim(args->>'subject'),120)) returning id into ticket;
 elsif action not in ('home','join') then raise exception 'Unknown partner action';end if;
 res:=v2_view(who,false);
 return jsonb_build_object('joined',true,'partner',res,'link',case when l.id is not null then jsonb_build_object('id',l.id,'product',l.book,'label',l.label,'channel',l.channel,'code',l.buyer_code) else null end,'ticket',ticket);
end $function$;

CREATE OR REPLACE FUNCTION public.bp_v2_admin(session_token text, action text, args jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'bookivo_partners', 'pg_catalog'
AS $function$
declare who uuid;k text;pct int;days int;w payouts;s sales;requested text;ref text;result jsonb;
begin
 if nullif(session_token,'') is null or not exists(select 1 from public.bv_admin_sessions where hash=encode(sha256(convert_to(session_token,'UTF8')),'hex') and expires>now()) then raise exception 'Admin sign-in required';end if;
 if action='boost' then
  pct:=(args->>'rate')::int; days:=coalesce((args->>'days')::int,365);
  if pct not between 21 and 40 or days not between 1 and 3650 or coalesce((args->>'max')::int,1)<>1 then raise exception 'Boost must be 21–40%%, one-time, with a valid duration';end if;
  k:=coalesce(nullif(upper(trim(args->>'code')),''),'INV-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,12)));
  if k !~ '^[A-Z0-9-]{4,32}$' then raise exception 'Use a unique 4–32 character code';end if;
  insert into boosts(code,rate,expires,rate_days) values(k,pct,now()+interval '30 days',days);
  insert into v2_audit(description) values('Created invitation '||k||' ('||pct||'%)');
 elsif action='revoke' then
  update boosts set expires=now() where code=args->>'code' and claimed is null;
  if not found then raise exception 'Only unused invites may be revoked';end if;
  insert into v2_audit(description) values('Revoked invitation '||(args->>'code'));
 elsif action='payout' then
  requested:=args->>'status';ref:=left(trim(coalesce(args->>'reference','')),180);
  if requested not in ('Processing','Completed','Declined') or (requested<>'Processing' and ref='') then raise exception 'Enter a payment reference or decline reason';end if;
  select * into w from payouts where id=(args->>'id')::uuid for update;
  if w.id is null or w.state not in ('Requested','Processing') then raise exception 'Request already processed';end if;
  perform 1 from partners where id=w.partner for update;
  update payouts set state=case when requested='Completed' then 'Paid' else requested end,reference=ref,updated_at=now() where id=w.id;
  insert into v2_audit(description) values('Withdrawal '||w.id::text||': '||requested);
 elsif action='reverse' then
  ref:=left(trim(coalesce(args->>'reference','')),180);
  if ref='' then raise exception 'Enter verified refund reference';end if;
  select * into s from sales where id=(args->>'id')::uuid and status='Qualified';
  if s.id is null then raise exception 'Sale is not reversible';end if;
  perform 1 from partners where id=s.partner for update;
  update sales set status='Reversed',reversal_reference=ref where id=s.id and status='Qualified';
  if not found then raise exception 'Already reversed';end if;
  insert into v2_audit(description) values('Reversed order commission '||s.id::text);
 elsif action='product' then
  if not exists(select from public.bv_books where id=args->>'id' and active and price_paise>0 and id not like 'audio-%') then raise exception 'Choose a paid ebook';end if;
  if (args->>'eligible')::boolean then
   update public.bv_offers set book_ids=array(select distinct a from unnest(coalesce(book_ids,'{}')||array[args->>'id']) a order by a) where code='PARTNER_PATTERN';
  else
   update public.bv_offers set book_ids=array_remove(coalesce(book_ids,'{}'),args->>'id') where code='PARTNER_PATTERN';
  end if;
  insert into v2_audit(description) values('Changed eligibility for '||(args->>'id'));
 elsif action='ticket' then
  ref:=trim(coalesce(args->>'reply','')); if ref='' or length(ref)>2000 then raise exception 'Enter a reply (up to 2000 characters)'; end if;
  update v2_tickets set state='Resolved',reply=ref,replied_at=now() where id=(args->>'id')::uuid and state='Open'; if not found then raise exception 'Ticket unavailable';end if;
  insert into v2_audit(description) values('Replied to support ticket '||(args->>'id'));
 elsif action<>'overview' then raise exception 'Unknown admin action';end if;
 -- Admin view is accessible only through this token-gated function.
 return jsonb_build_object('partners',coalesce((select jsonb_agg(v2_view(p.id,true)) from partners p),'[]'::jsonb),'products',public.bp_v2_catalog(),'boosts',coalesce((select jsonb_agg(jsonb_build_object('code',b.code,'rate',b.rate,'expires',coalesce(extract(epoch from expires)*1000,9999999999999),'days',coalesce(rate_days,3650),'max',1,'claims',case when claimed is null then '[]'::jsonb else jsonb_build_array(claimed) end)) from boosts b),'[]'::jsonb),'events',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'text',a.description,'created',extract(epoch from a.created)*1000) order by created desc) from v2_audit a),'[]'::jsonb),'tickets',coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'partner',t.partner,'name',t.contact_name,'email',t.contact_email,'subject',t.subject,'message',t.message,'state',t.state,'reply',t.reply,'replied',extract(epoch from t.replied_at)*1000,'created',extract(epoch from t.created)*1000) order by created desc) from v2_tickets t),'[]'::jsonb),'code',k);
end $function$;


