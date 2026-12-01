-- =====================================================================
-- Self-test for the promo system. Run the WHOLE file in the SQL Editor.
-- It creates temporary test codes (names start with ZZTEST), checks the rules,
-- then deletes everything it created. The last result table shows PASS / FAIL.
-- Every row must say PASS.
-- =====================================================================

create temp table results (n serial, test text, passed boolean, detail text);

do $$
declare
  v jsonb; b jsonb; cnt int; ok boolean; msg text; cid uuid;
  base jsonb := jsonb_build_object('groom','Test','bride','Test','phone','01000000000',
                  'package_price',8000,'addons_total',0,'transport',0,'notes','__test__');
begin
  delete from public.bookings    where notes = '__test__';
  delete from public.promo_codes where code like 'ZZTEST%';
  delete from public.blocked_dates where reason = '__test__';

  insert into public.promo_codes (code, percent, max_discount, active)
  values ('ZZTEST25', 25, 1000, true) returning id into cid;

  -- 1. the 1000 EGP ceiling (the example from the brief: 8000 -> -1000 -> 7000)
  v := public.validate_promo('ZZTEST25', 8000);
  insert into results(test,passed,detail) values
   ('25% of 8000 is capped: discount 1000, final 7000',
    (v->>'valid')::boolean and (v->>'discount')::numeric = 1000 and (v->>'final_package_price')::numeric = 7000, v::text);

  -- 2. below the ceiling the percentage applies as is
  v := public.validate_promo('ZZTEST25', 2000);
  insert into results(test,passed,detail) values
   ('25% of 2000 = 500 (under the cap)', (v->>'discount')::numeric = 500, v::text);

  -- 3. case and spaces do not matter
  v := public.validate_promo('  zztest25 ', 3000);
  insert into results(test,passed,detail) values
   ('code is case/space insensitive (25% of 3000 = 750)', (v->>'valid')::boolean and (v->>'discount')::numeric = 750, v::text);

  -- 4. unknown code
  v := public.validate_promo('ZZTEST-NOPE', 8000);
  insert into results(test,passed,detail) values
   ('unknown code is refused', not (v->>'valid')::boolean and v->>'reason' = 'invalid', v::text);

  -- 5. stopped code
  update public.promo_codes set active = false where id = cid;
  v := public.validate_promo('ZZTEST25', 8000);
  insert into results(test,passed,detail) values
   ('stopped (inactive) code is refused', not (v->>'valid')::boolean and v->>'reason' = 'inactive', v::text);
  begin
    perform public.create_booking(base || '{"promo_code":"ZZTEST25"}');
    ok := false;
  exception when others then ok := sqlerrm like 'promo:inactive%'; end;
  insert into results(test,passed,detail) values ('booking with a stopped code is refused', ok, null);
  update public.promo_codes set active = true where id = cid;

  -- 6. expired code
  update public.promo_codes set ends_at = now() - interval '1 hour' where id = cid;
  v := public.validate_promo('ZZTEST25', 8000);
  insert into results(test,passed,detail) values
   ('expired code is refused', not (v->>'valid')::boolean and v->>'reason' = 'expired', v::text);
  begin
    perform public.create_booking(base || '{"promo_code":"ZZTEST25"}');
    ok := false;
  exception when others then ok := sqlerrm like 'promo:expired%'; end;
  insert into results(test,passed,detail) values ('booking with an expired code is refused', ok, null);
  update public.promo_codes set ends_at = null where id = cid;

  -- 7. not started yet
  update public.promo_codes set starts_at = now() + interval '1 hour' where id = cid;
  v := public.validate_promo('ZZTEST25', 8000);
  insert into results(test,passed,detail) values
   ('code that has not started yet is refused', not (v->>'valid')::boolean and v->>'reason' = 'not_started', v::text);
  update public.promo_codes set starts_at = null where id = cid;

  -- 8. the database itself refuses a cap above 1000
  begin
    insert into public.promo_codes (code, percent, max_discount) values ('ZZTEST-BIG', 10, 5000);
    ok := false;
  exception when check_violation then ok := true; end;
  insert into results(test,passed,detail) values ('max_discount above 1000 is rejected by the database', ok, null);

  -- 9. usage limit: 1 use only
  update public.promo_codes set max_uses = 1, used_count = 0 where id = cid;
  b := public.create_booking(base || '{"promo_code":"zztest25"}');
  select used_count into cnt from public.promo_codes where id = cid;
  insert into results(test,passed,detail) values
   ('first booking works: discount 1000, total 7000, use counted',
    (b->>'ok')::boolean and (b->>'discount')::numeric = 1000 and (b->>'total')::numeric = 7000 and cnt = 1, b::text);
  begin
    perform public.create_booking(base || '{"promo_code":"ZZTEST25"}');
    ok := false;
  exception when others then ok := sqlerrm like 'promo:exhausted%'; end;
  select count(*) into cnt from public.bookings where notes = '__test__';
  insert into results(test,passed,detail) values
   ('second booking is refused (limit 1) and nothing extra is saved', ok and cnt = 1, 'saved bookings: ' || cnt);

  -- 10. a booking without a code still works and gives no discount
  b := public.create_booking(base);
  insert into results(test,passed,detail) values
   ('booking without a code: no discount, full price', (b->>'discount')::numeric = 0 and (b->>'total')::numeric = 8000, b::text);

  -- 11. unlimited code can be used more than once
  update public.promo_codes set max_uses = null, used_count = 0 where id = cid;
  perform public.create_booking(base || '{"promo_code":"ZZTEST25"}');
  perform public.create_booking(base || '{"promo_code":"ZZTEST25"}');
  select used_count into cnt from public.promo_codes where id = cid;
  insert into results(test,passed,detail) values ('unlimited code counts every use', cnt = 2, 'used_count: ' || cnt);

  -- 12. total = package - discount + add-ons + transport
  b := public.create_booking(base || '{"promo_code":"ZZTEST25","addons_total":3000,"transport":1500}');
  insert into results(test,passed,detail) values
   ('total = 8000 - 1000 + 3000 + 1500 = 11500', (b->>'total')::numeric = 11500, b::text);

  -- 13. only admins can cancel / confirm
  begin
    perform public.set_booking_status((b->>'id')::uuid, 'cancelled');
    ok := false;
  exception when others then ok := true; end;
  insert into results(test,passed,detail) values ('a non-admin cannot cancel a booking', ok, null);

  -- 13b. blocked dates: a blocked day cannot be booked and is listed for the calendar
  insert into public.blocked_dates (day, reason) values (current_date + 45, '__test__');
  v := public.get_blocked_dates();
  insert into results(test,passed,detail) values
   ('blocked day appears in get_blocked_dates()', v ? to_char(current_date + 45, 'YYYY-MM-DD'), v::text);
  begin
    perform public.create_booking(base || jsonb_build_object('event_date', to_char(current_date + 45, 'YYYY-MM-DD')));
    ok := false;
  exception when others then ok := sqlerrm like 'date_blocked%'; end;
  insert into results(test,passed,detail) values ('booking a blocked day is refused', ok, null);
  b := public.create_booking(base || jsonb_build_object('event_date', to_char(current_date + 46, 'YYYY-MM-DD')));
  insert into results(test,passed,detail) values ('booking an open day works', (b->>'ok')::boolean, b::text);
  begin
    perform public.set_blocked(current_date + 50, current_date + 51, true, '__test__');
    ok := false;
  exception when others then ok := sqlerrm like 'not_allowed%'; end;
  insert into results(test,passed,detail) values ('a non-admin cannot block or open days', ok, null);

  -- 14. the public (anon) role: no direct table access, but it can use the two customer functions
  --     (results are collected in variables and written after "reset role")
  declare o1 boolean; o2 boolean; o3 boolean; o4 boolean; o5 boolean; o6 boolean; o7 boolean;
  begin
    set local role anon;
    begin perform 1 from public.promo_codes limit 1; o1 := false;
    exception when insufficient_privilege then o1 := true; end;
    begin perform 1 from public.bookings limit 1; o2 := false;
    exception when insufficient_privilege then o2 := true; end;
    begin update public.promo_codes set percent = 100; o3 := false;
    exception when insufficient_privilege then o3 := true; end;
    begin perform public.set_booking_status((b->>'id')::uuid, 'cancelled'); o4 := false;
    exception when insufficient_privilege then o4 := true; end;
    begin v := public.validate_promo('ZZTEST25', 8000); o5 := (v->>'valid')::boolean;
    exception when others then o5 := false; end;
    begin v := public.get_blocked_dates(); o6 := jsonb_typeof(v) = 'array';
    exception when others then o6 := false; end;
    begin perform public.set_blocked(current_date + 60, current_date + 60, true, null); o7 := false;
    exception when insufficient_privilege then o7 := true; end;
    reset role;
    insert into results(test,passed,detail) values
      ('public cannot read promo_codes', o1, null),
      ('public cannot read bookings', o2, null),
      ('public cannot change a discount', o3, null),
      ('public cannot call the admin function', o4, null),
      ('public CAN check a code (Apply button)', o5, null),
      ('public CAN read the blocked-days list (calendar)', o6, null),
      ('public cannot block or open days', o7, null);
  end;

  -- clean up everything this test created
  delete from public.bookings    where notes = '__test__';
  delete from public.promo_codes where code like 'ZZTEST%';
  delete from public.blocked_dates where reason = '__test__';
end $$;

select n, case when passed then 'PASS' else 'FAIL' end as result, test, detail
from results order by n;
