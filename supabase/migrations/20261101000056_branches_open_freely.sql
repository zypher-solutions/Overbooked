-- The owner opens branches freely (decided 8 Dec 2026); Zypher bills each open branch afterwards.
-- 055's limits now follow the open branches: 4 logins and 600 pieces per active branch (at least 1), plus add-ons.
-- shops.paid_branches and the branch limit go.

DROP TRIGGER trg_enforce_branch_limit ON public.branches;
DROP FUNCTION public.enforce_branch_limit();

CREATE OR REPLACE FUNCTION public.shop_limit(p_shop_id uuid, p_kind text)
RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_catalog AS $$
  WITH b AS (SELECT GREATEST(1, count(*))::integer AS n FROM public.branches WHERE shop_id = p_shop_id AND is_active)
  SELECT CASE p_kind
    WHEN 'logins' THEN 4 * b.n + s.extra_logins
    WHEN 'units' THEN 600 * b.n + s.extra_units
  END FROM public.shops s, b WHERE s.id = p_shop_id;
$$;
REVOKE ALL ON FUNCTION public.shop_limit(uuid, text) FROM PUBLIC, anon, authenticated;

-- 055's version without paid branches
CREATE OR REPLACE FUNCTION public.update_shop(p_shop_id uuid, p jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  s public.shops;
  v_xlogins integer;
  v_xunits integer;
  v_branches integer;
  v_logins integer;
  v_units integer;
BEGIN
  PERFORM public._require_zypher();
  SELECT * INTO s FROM public.shops WHERE id = p_shop_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Shop not found'; END IF;
  v_xlogins := COALESCE((p ->> 'extra_logins')::integer, s.extra_logins);
  v_xunits := COALESCE((p ->> 'extra_units')::integer, s.extra_units);
  IF v_xlogins < 0 OR v_xunits < 0 THEN
    RAISE EXCEPTION 'Extra logins and pieces cannot be negative';
  END IF;
  SELECT GREATEST(1, count(*)) INTO v_branches FROM public.branches WHERE shop_id = p_shop_id AND is_active;
  SELECT count(*) INTO v_logins FROM public.profiles WHERE shop_id = p_shop_id AND is_active AND role <> 'support';
  SELECT count(*) INTO v_units FROM public.units WHERE shop_id = p_shop_id AND status <> 'retired';
  IF 4 * v_branches + v_xlogins < v_logins THEN
    RAISE EXCEPTION 'The shop has % active logins; these numbers allow %', v_logins, 4 * v_branches + v_xlogins;
  END IF;
  IF 600 * v_branches + v_xunits < v_units THEN
    RAISE EXCEPTION 'The shop has % pieces of stock; these numbers allow %', v_units, 600 * v_branches + v_xunits;
  END IF;
  UPDATE public.shops SET
    name = COALESCE(NULLIF(btrim(p ->> 'name'), ''), name),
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

-- 055's version without paid branches
CREATE OR REPLACE FUNCTION public._act_shops()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_ch jsonb;
  k text;
  o jsonb := COALESCE(OLD.settings, '{}');
  n jsonb := COALESCE(NEW.settings, '{}');
  v_sub jsonb;
BEGIN
  v_sub := public._act_change('Extra logins', OLD.extra_logins::text, NEW.extra_logins::text)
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

ALTER TABLE public.shops DROP COLUMN paid_branches;
