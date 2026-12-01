-- Run AFTER you created your admin user in: Authentication > Users > Add user
-- 1) Replace the email below with YOUR admin email (the same one you created).
-- 2) Run it. It returns one row if it worked.

insert into public.admins (user_id)
select id from auth.users where lower(email) = lower('PUT-YOUR-ADMIN-EMAIL-HERE@example.com')
on conflict do nothing;

select a.user_id, u.email from public.admins a join auth.users u on u.id = a.user_id;
