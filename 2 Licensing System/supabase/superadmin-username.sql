-- Homeo Guru — let the Super Admin log in with the username "superadmin" instead of the Gmail address.
-- Run once in Supabase: SQL Editor → New query → paste → Run. Your password stays the same.
update auth.users set email = 'superadmin@users.homoeo.app'
 where email = 'salemvigneshhospital@gmail.com';
update auth.identities set identity_data = identity_data || '{"email":"superadmin@users.homoeo.app"}'::jsonb
 where provider = 'email' and user_id = (select id from auth.users where email = 'superadmin@users.homoeo.app');
select u.email, p.username, p.role from auth.users u join homeo.profiles p on p.id = u.id where p.role = 'super_admin';
