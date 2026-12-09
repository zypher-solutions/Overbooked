-- One plan (migrations 055, 056): 4 logins and 600 pieces per open branch, plus add-ons; and the handover photo cleanup (054).
-- Run: npx supabase db reset && npx supabase test db   (uses the seeded demo shops; everything is rolled back)
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET search_path = public, extensions;
SELECT plan(14);

\set bridal_shop '''5a000000-0000-0000-0000-000000000001'''
\set bridal_staff '''aaaaaaaa-0000-0000-0000-000000000013'''

-- the demo bridal shop has 2 open branches (seed)
SELECT is(shop_limit(:bridal_shop, 'units'), 1200, '2 open branches allow 1,200 pieces');
SELECT is(shop_limit(:bridal_shop, 'logins'), 8, '2 open branches allow 8 logins');
UPDATE shops SET extra_units = 500, extra_logins = 1 WHERE id = :bridal_shop;
SELECT is(array[shop_limit(:bridal_shop, 'units'), shop_limit(:bridal_shop, 'logins')], array[1700, 9], 'add-ons add to the limits');
UPDATE shops SET extra_units = 0, extra_logins = 0 WHERE id = :bridal_shop;

-- filled to exactly 1,200 pieces
INSERT INTO units (shop_id, product_id, variation_id, branch_id, code)
SELECT :bridal_shop, v.product_id, v.id, 'b0000000-0000-0000-0000-000000000001', 'QA-LIM-' || g
FROM product_variations v, generate_series(1, 1200 - (SELECT count(*) FROM units WHERE shop_id = :bridal_shop AND status <> 'retired')) g
WHERE v.id = 'e0000000-0000-0000-0000-000000000012';
SELECT is((SELECT count(*)::int FROM units WHERE shop_id = :bridal_shop AND status <> 'retired'), 1200, 'shop is at its limit');

CREATE FUNCTION pg_temp.add_piece(p_code text, p_status text DEFAULT 'available') RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.units (shop_id, product_id, variation_id, branch_id, code, status)
  SELECT shop_id, product_id, id, 'b0000000-0000-0000-0000-000000000001', p_code, p_status
  FROM public.product_variations WHERE id = 'e0000000-0000-0000-0000-000000000012';
$$;
SELECT throws_like($$ SELECT pg_temp.add_piece('QA-LIM-OVER') $$, 'Your subscription covers 1,200 pieces of stock%',
  'piece 1,201 is refused');
SELECT lives_ok($$ SELECT pg_temp.add_piece('QA-LIM-RET', 'retired') $$, 'a retired piece does not count');
SELECT throws_like($$ UPDATE units SET status = 'available' WHERE code = 'QA-LIM-RET' AND shop_id = '5a000000-0000-0000-0000-000000000001' $$,
  'Your subscription covers%', 'bringing a retired piece back counts again');
UPDATE units SET status = 'retired' WHERE code = 'QA-LIM-1' AND shop_id = :bridal_shop;
SELECT lives_ok($$ SELECT pg_temp.add_piece('QA-LIM-NEW') $$, 'retiring a piece frees a place');
-- as Zypher, so the change has a person to log
SELECT set_config('request.jwt.claims', json_build_object('sub', 'aaaaaaaa-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
UPDATE shops SET extra_units = 500 WHERE id = :bridal_shop;
SELECT lives_ok($$ SELECT pg_temp.add_piece('QA-LIM-PACK') $$, 'a pieces add-on lets the shop add more');

-- opening a branch raises the limits; switching it off lowers them again
INSERT INTO branches (id, shop_id, name, slug) VALUES ('b0000000-0000-0000-0000-0000000000f1', :bridal_shop, 'QA third', 'qa-third');
SELECT is(shop_limit(:bridal_shop, 'logins'), 8 + 4 + 0, 'a third branch opens freely and brings 4 logins');
UPDATE branches SET is_active = false WHERE id = 'b0000000-0000-0000-0000-0000000000f1';
SELECT is(shop_limit(:bridal_shop, 'logins'), 8, 'a closed branch no longer counts');

-- the owner sees subscription changes in the activity log, marked important
SELECT ok((SELECT important AND changes ? 'Extra pieces' FROM activity_log WHERE shop_id = :bridal_shop AND action = 'settings_changed'
           ORDER BY id DESC LIMIT 1), 'an add-on change is logged as important');

-- only the server's cleanup route may list or clear handover photos
SET LOCAL role authenticated;
SELECT set_config('request.jwt.claims', json_build_object('sub', :bridal_staff, 'role', 'authenticated')::text, true);
SELECT throws_like($$ SELECT * FROM handover_photos_due(10) $$, 'permission denied%', 'shop logins cannot run the cleanup');
SELECT throws_like($$ SELECT shop_limit('5a000000-0000-0000-0000-000000000001', 'units') $$, 'permission denied%', 'shop logins cannot call shop_limit');

SELECT * FROM finish();
ROLLBACK;
