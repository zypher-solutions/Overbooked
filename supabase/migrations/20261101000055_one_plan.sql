-- One plan (decided 7 Dec 2026), replacing 054's Basic / Professional / Enterprise limits.
--   Every feature for every shop. Each paid branch brings 4 logins and 600 pieces of stock.
--   Add-ons Zypher switches on after a call: extra logins and extra pieces (blocks of 500, but any number is stored).
--   Branches are paid for: the owner can open branches up to `paid_branches`; Zypher raises it when a branch is paid.
-- shops.plan is no longer read by anything (kept so old rows and the activity log history stay readable).
-- "Pieces" are units that are not retired. Accessories (add_ons) are not counted.

ALTER TABLE public.shops
  ADD COLUMN paid_branches integer NOT NULL DEFAULT 1 CHECK (paid_branches >= 1),
  ADD COLUMN extra_logins integer NOT NULL DEFAULT 0 CHECK (extra_logins >= 0),
  ADD COLUMN extra_units integer NOT NULL DEFAULT 0 CHECK (extra_units >= 0);
UPDATE public.shops s SET paid_branches = GREATEST(1, (SELECT count(*) FROM public.branches b WHERE b.shop_id = s.id AND b.is_active));
-- 020: columns of shops are granted one by one
GRANT SELECT (paid_branches, extra_logins, extra_units) ON public.shops TO authenticated;

CREATE OR REPLACE FUNCTION public.shop_limit(p_shop_id uuid, p_kind text)
RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_catalog AS $$
  SELECT CASE p_kind
    WHEN 'branches' THEN paid_branches
    WHEN 'logins' THEN 4 * paid_branches + extra_logins
    WHEN 'units' THEN 600 * paid_branches + extra_units
  END FROM public.shops WHERE id = p_shop_id;
$$;
REVOKE ALL ON FUNCTION public.shop_limit(uuid, text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.enforce_branch_limit()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_limit integer;
BEGIN
  IF NEW.is_active IS NOT TRUE OR (TG_OP = 'UPDATE' AND OLD.is_active) THEN
    RETURN NEW;
  END IF;
  PERFORM 1 FROM public.shops WHERE id = NEW.shop_id FOR UPDATE;
  v_limit := public.shop_limit(NEW.shop_id, 'branches');
  IF (SELECT count(*) FROM public.branches WHERE shop_id = NEW.shop_id AND is_active AND id <> NEW.id) >= v_limit THEN
    RAISE EXCEPTION 'Your subscription covers % active branch(es). Contact Zypher to add a branch.', v_limit;
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.enforce_login_limit()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_limit integer;
BEGIN
  IF NEW.is_active IS NOT TRUE OR NEW.shop_id IS NULL OR NEW.role = 'support'
     OR (TG_OP = 'UPDATE' AND OLD.is_active AND OLD.shop_id IS NOT DISTINCT FROM NEW.shop_id AND OLD.role = NEW.role) THEN
    RETURN NEW;
  END IF;
  PERFORM 1 FROM public.shops WHERE id = NEW.shop_id FOR UPDATE;
  v_limit := public.shop_limit(NEW.shop_id, 'logins');
  IF (SELECT count(*) FROM public.profiles WHERE shop_id = NEW.shop_id AND is_active AND role <> 'support' AND id <> NEW.id) >= v_limit THEN
    RAISE EXCEPTION 'Your subscription covers % logins. Switch off an old login or contact Zypher for more.', v_limit;
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.enforce_unit_limit()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_limit integer;
BEGIN
  IF NEW.status = 'retired' OR (TG_OP = 'UPDATE' AND OLD.status <> 'retired') THEN
    RETURN NEW;
  END IF;
  PERFORM 1 FROM public.shops WHERE id = NEW.shop_id FOR UPDATE;
  v_limit := public.shop_limit(NEW.shop_id, 'units');
  IF (SELECT count(*) FROM public.units WHERE shop_id = NEW.shop_id AND status <> 'retired' AND id <> NEW.id) >= v_limit THEN
    RAISE EXCEPTION 'Your subscription covers % pieces of stock. Retire old pieces or contact Zypher for more.',
      to_char(v_limit, 'FM9,999,999');
  END IF;
  RETURN NEW;
END $$;

-- 054's version, limits from shop_limit
CREATE OR REPLACE FUNCTION public.setup_check_invite(p_shop_id uuid, p_role text, p_branch_id uuid)
RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_limit integer;
BEGIN
  PERFORM public._require_setup_shop(p_shop_id);
  IF p_role IS NULL OR p_role NOT IN ('owner', 'manager', 'staff', 'support') THEN RAISE EXCEPTION 'Invalid role'; END IF;
  IF public.is_platform_admin() THEN
    IF p_role <> 'support' AND public._shop_has_live_owner(p_shop_id) THEN
      RAISE EXCEPTION 'This shop''s owner adds its staff now';
    END IF;
  ELSIF p_role = 'support' THEN
    RAISE EXCEPTION 'Only Zypher creates a Zypher support login';
  END IF;
  IF p_role IN ('manager', 'staff') AND p_branch_id IS NULL THEN RAISE EXCEPTION 'Managers and staff need a branch'; END IF;
  IF p_branch_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.branches WHERE id = p_branch_id AND shop_id = p_shop_id) THEN
    RAISE EXCEPTION 'Branch not found in this shop';
  END IF;
  IF p_role <> 'support' THEN
    v_limit := public.shop_limit(p_shop_id, 'logins');
    IF (SELECT count(*) FROM public.profiles WHERE shop_id = p_shop_id AND is_active AND role <> 'support') >= v_limit THEN
      RAISE EXCEPTION 'Your subscription covers % logins. Switch off an old login or contact Zypher for more', v_limit;
    END IF;
  END IF;
END $$;

-- 054's version: takes paid_branches, extra_logins and extra_units instead of a plan, and refuses numbers below what
-- the shop already uses
CREATE OR REPLACE FUNCTION public.update_shop(p_shop_id uuid, p jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  s public.shops;
  v_paid integer;
  v_xlogins integer;
  v_xunits integer;
  v_branches integer;
  v_logins integer;
  v_units integer;
BEGIN
  PERFORM public._require_zypher();
  SELECT * INTO s FROM public.shops WHERE id = p_shop_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Shop not found'; END IF;
  v_paid := COALESCE((p ->> 'paid_branches')::integer, s.paid_branches);
  v_xlogins := COALESCE((p ->> 'extra_logins')::integer, s.extra_logins);
  v_xunits := COALESCE((p ->> 'extra_units')::integer, s.extra_units);
  IF v_paid < 1 OR v_xlogins < 0 OR v_xunits < 0 THEN
    RAISE EXCEPTION 'Paid branches is at least 1; extra logins and pieces cannot be negative';
  END IF;
  SELECT count(*) INTO v_branches FROM public.branches WHERE shop_id = p_shop_id AND is_active;
  SELECT count(*) INTO v_logins FROM public.profiles WHERE shop_id = p_shop_id AND is_active AND role <> 'support';
  SELECT count(*) INTO v_units FROM public.units WHERE shop_id = p_shop_id AND status <> 'retired';
  IF v_paid < v_branches THEN
    RAISE EXCEPTION 'The shop has % active branches; switch one off before lowering paid branches to %', v_branches, v_paid;
  END IF;
  IF 4 * v_paid + v_xlogins < v_logins THEN
    RAISE EXCEPTION 'The shop has % active logins; these numbers allow %', v_logins, 4 * v_paid + v_xlogins;
  END IF;
  IF 600 * v_paid + v_xunits < v_units THEN
    RAISE EXCEPTION 'The shop has % pieces of stock; these numbers allow %', v_units, 600 * v_paid + v_xunits;
  END IF;
  UPDATE public.shops SET
    name = COALESCE(NULLIF(btrim(p ->> 'name'), ''), name),
    paid_branches = v_paid,
    extra_logins = v_xlogins,
    extra_units = v_xunits,
    monthly_fee = COALESCE(round((p ->> 'monthly_fee')::numeric, 2), monthly_fee),
    status = COALESCE(p ->> 'status', status),
    phone = CASE WHEN p ? 'phone' THEN NULLIF(btrim(p ->> 'phone'), '') ELSE phone END,
    email = CASE WHEN p ? 'email' THEN NULLIF(btrim(p ->> 'email'), '') ELSE email END,
    address = CASE WHEN p ? 'address' THEN NULLIF(btrim(p ->> 'address'), '') ELSE address END,
    business_types = CASE WHEN p ? 'business_types' THEN ARRAY(SELECT jsonb_array_elements_text(p -> 'business_types'))
                          ELSE business_types END,
    settings = settings || COALESCE(p -> 'settings', '{}'),
    notes = COALESCE(p ->> 'notes', notes)
  WHERE id = p_shop_id;
  -- a newly added business type gets its category
  INSERT INTO public.categories (shop_id, name, template_key)
  SELECT p_shop_id, t.name, t.key FROM public.shops s2 JOIN public.business_templates t ON t.key = ANY (s2.business_types)
  WHERE s2.id = p_shop_id AND NOT EXISTS (SELECT 1 FROM public.categories c WHERE c.shop_id = p_shop_id AND c.template_key = t.key)
  ON CONFLICT DO NOTHING;
END $$;

-- 034's version: logs the subscription numbers instead of the plan
CREATE OR REPLACE FUNCTION public._act_shops()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_ch jsonb;
  k text;
  o jsonb := COALESCE(OLD.settings, '{}');
  n jsonb := COALESCE(NEW.settings, '{}');
  v_sub jsonb;
BEGIN
  v_sub := public._act_change('Paid branches', OLD.paid_branches::text, NEW.paid_branches::text)
        || public._act_change('Extra logins', OLD.extra_logins::text, NEW.extra_logins::text)
        || public._act_change('Extra pieces', OLD.extra_units::text, NEW.extra_units::text);
  v_ch := public._act_change('Shop name', OLD.name, NEW.name)
       || public._act_change('Phone', OLD.phone, NEW.phone)
       || public._act_change('Email', OLD.email, NEW.email)
       || public._act_change('Address', OLD.address, NEW.address)
       || public._act_change('City', OLD.city, NEW.city)
       || public._act_change('State', OLD.state, NEW.state)
       || public._act_change('PIN code', OLD.pincode, NEW.pincode)
       || public._act_change('GSTIN', OLD.gstin, NEW.gstin)
       || public._act_change('Logo', CASE WHEN OLD.logo_url IS DISTINCT FROM NEW.logo_url THEN CASE WHEN OLD.logo_url IS NULL THEN NULL ELSE 'Old logo' END END,
                                     CASE WHEN OLD.logo_url IS DISTINCT FROM NEW.logo_url THEN CASE WHEN NEW.logo_url IS NULL THEN 'Removed' ELSE 'New logo' END END)
       || public._act_change('Time zone', OLD.timezone, NEW.timezone)
       || public._act_change('Booking number prefix', OLD.token_prefix, NEW.token_prefix)
       || public._act_change('Business types', array_to_string(OLD.business_types, ', '), array_to_string(NEW.business_types, ', '))
       || v_sub
       || public._act_change('Shop status', public._act_words(OLD.status), public._act_words(NEW.status));
  FOR k IN SELECT jsonb_object_keys(o) UNION SELECT jsonb_object_keys(n) LOOP
    CONTINUE WHEN k = 'features';
    v_ch := v_ch || public._act_change(public._act_words(k), left(o ->> k, 120), left(n ->> k, 120));
  END LOOP;
  FOR k IN SELECT jsonb_object_keys(COALESCE(o -> 'features', '{}')) UNION SELECT jsonb_object_keys(COALESCE(n -> 'features', '{}')) LOOP
    v_ch := v_ch || public._act_change('Feature: ' || public._act_words(k),
                                       CASE (o -> 'features' ->> k) WHEN 'true' THEN 'On' WHEN 'false' THEN 'Off' ELSE o -> 'features' ->> k END,
                                       CASE (n -> 'features' ->> k) WHEN 'true' THEN 'On' WHEN 'false' THEN 'Off' ELSE n -> 'features' ->> k END);
  END LOOP;
  PERFORM public._act_log(NEW.id, NULL, 'settings', 'settings_changed', 1, 'shop', NEW.id, NEW.name, 'Changed the shop settings',
                          v_ch ? 'Shop status' OR v_sub <> '{}'::jsonb, v_ch);
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public._act_shops() FROM PUBLIC, anon, authenticated, app_rpc;

DROP FUNCTION public.plan_limit(text, text);
DROP FUNCTION public.plan_label(text);
