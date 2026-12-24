CREATE OR REPLACE FUNCTION bookivo_partners.bp_withdraw(amount_rupees integer, method text, upi text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'bookivo_partners', 'pg_catalog'
AS $function$
declare who uuid:=auth.uid();tel text;result uuid;
begin
 if who is null then raise exception 'Sign in first';end if;
 perform 1 from partners where id=who for update;
 if not found then raise exception 'Join Bookivo Partners first';end if;
 select phone into tel from auth.users where id=who and phone_confirmed_at is not null;
 if nullif(tel,'') is null then raise exception 'Verify your mobile number first';end if;
 if exists(select 1 from payouts where partner=who and created>now()-interval '24 hours') then raise exception 'Only one withdrawal request every 24 hours';end if;
 perform sync(who);
 if amount_rupees is null or amount_rupees<100 or amount_rupees>(wallet(who)->>'available')::int then raise exception 'Insufficient available earnings';end if;
 if method='UPI' then
  if amount_rupees<200 or coalesce(upi,'') !~ '^[A-Za-z0-9._-]{2,100}@[A-Za-z0-9.-]{2,50}$' then raise exception 'Enter a valid UPI ID and at least ₹200';end if;
 elsif method='Amazon' then if amount_rupees not in (100,200,500,1000) then raise exception 'Invalid Amazon gift card value';end if;
 elsif method='Google Play' then if amount_rupees not in (100,200,500) then raise exception 'Invalid Google Play gift card value';end if;
 else raise exception 'Invalid withdrawal method';end if;
 insert into payouts(partner,amount,method,destination,phone,updated_at) values(who,amount_rupees,method,case when method='UPI' then trim(upi) end,tel,now()) returning id into result;
 return result;
end $function$;
