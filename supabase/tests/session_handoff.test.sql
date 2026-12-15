-- Existing devices, new sign-ins, and owner actions must affect only the intended session.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET search_path = public, extensions;
SELECT plan(17);

\set owner '''aaaaaaaa-0000-0000-0000-000000000011'''
\set staff '''aaaaaaaa-0000-0000-0000-000000000013'''
\set owner_session '''e5000000-0000-0000-0000-000000000001'''
\set first_session '''e5000000-0000-0000-0000-000000000002'''
\set second_session '''e5000000-0000-0000-0000-000000000003'''
\set third_session '''e5000000-0000-0000-0000-000000000004'''

CREATE FUNCTION pg_temp.act_as(p_user uuid, p_session uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_user, 'session_id', p_session,
    'iss', 'https://supabase.local/auth/v1', 'role', 'authenticated', 'aal', 'aal1')::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;
GRANT EXECUTE ON FUNCTION pg_temp.act_as(uuid, uuid) TO authenticated;

INSERT INTO auth.sessions (id, user_id, created_at, aal) VALUES
  (:owner_session, :owner, now() - interval '4 minutes', 'aal1'),
  (:first_session, :staff, now() - interval '3 minutes', 'aal1'),
  (:second_session, :staff, now() - interval '2 minutes', 'aal1');

SELECT pg_temp.act_as(:owner, :owner_session);
SELECT is(public.sync_shop_device('device-own-test', 'Owner laptop', true), 'ok', 'owner signs in');
SELECT pg_temp.act_as(:staff, :first_session);
SELECT is(public.get_my_role(), NULL::text, 'unclaimed sessions cannot access the shop');
SELECT is(public.sync_shop_device('device-first-test', 'First tablet', true), 'ok', 'staff signs in on first device');
SELECT is(public.sync_shop_device('device-first-test', 'First tablet'), 'ok', 'tabs sharing a session can recheck it');
SELECT pg_temp.act_as(:staff, :second_session);
SELECT is(public.sync_shop_device('device-second-test', 'Second phone', true), 'ok', 'newer login takes over');
SELECT pg_temp.act_as(:staff, :first_session);
SELECT is(public.get_my_role(), NULL::text, 'the original JWT no longer grants access');
SELECT is(public.sync_shop_device('device-first-test', 'First tablet', true), 'replaced', 'an old session cannot retake the login');

SELECT pg_temp.act_as(:owner, :owner_session);
SELECT is((SELECT count(*) FROM public.shop_signed_in_devices()), 2::bigint, 'owner sees the latest staff device and their own');
SELECT is(public.sign_out_shop_device((SELECT id FROM login_devices WHERE device_key = 'device-second-test')), true, 'owner can sign out the staff device');
SELECT is(public.sign_out_shop_device((SELECT id FROM login_devices WHERE device_key = 'device-second-test')), false, 'repeating sign-out has no further effect');
SELECT is((SELECT is_active FROM login_devices WHERE device_key = 'device-second-test'), true, 'remote sign-out does not block the device');
SELECT pg_temp.act_as(:staff, :second_session);
SELECT is(public.sync_shop_device('device-second-test', 'Second phone', true), 'signed_out', 'even a recheck cannot reuse the remotely ended session');
SELECT is(public.current_shop_id(), NULL::uuid, 'the ended session cannot access shop records');

RESET ROLE;
INSERT INTO auth.sessions (id, user_id, created_at, aal) VALUES (:third_session, :staff, now() - interval '1 minute', 'aal1');
SELECT pg_temp.act_as(:staff, :third_session);
SELECT is(public.sync_shop_device('device-second-test', 'Second phone', true), 'ok', 'a fresh login on the same phone works');
SELECT pg_temp.act_as(:owner, :owner_session);
SELECT lives_ok($$ SELECT setup_set_person('5a000000-0000-0000-0000-000000000001',
  'aaaaaaaa-0000-0000-0000-000000000013', '{"is_active":false}') $$, 'owner disables the account separately');
SELECT pg_temp.act_as(:staff, :third_session);
SELECT is(public.sync_shop_device('device-second-test', 'Second phone', true), 'inactive', 'account disabling prevents sign-in');
SELECT is(public.get_my_role(), NULL::text, 'account disabling also ends the active session');

SELECT * FROM finish();
ROLLBACK;
