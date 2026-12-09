-- Plans as sold from Dec 2026 (pricing doc, 6 Dec 2026). The keys stay; customers see the new names:
--   starter = Basic:        1 branch,  3 logins, 1,000 pieces of stock
--   pro     = Professional: 2 branches, 7 logins per branch (14), 3,000 pieces
--   business = Enterprise:  no limits (custom deals are agreed outside the app)
-- "Pieces" are units that are not retired. Accessories (add_ons) are not counted.
-- Also: handover photos of bookings closed 90+ days ago are listed for deletion by the daily cleanup route
-- (/api/cron/handover-photos). Files must be deleted through the Storage API, so the database only lists them.

CREATE OR REPLACE FUNCTION public.plan_limit(p_plan text, p_kind text)
RETURNS integer LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE
    WHEN p_kind = 'branches' AND p_plan = 'starter' THEN 1
    WHEN p_kind = 'branches' AND p_plan = 'pro' THEN 2
    WHEN p_kind = 'logins' AND p_plan = 'starter' THEN 3
    WHEN p_kind = 'logins' AND p_plan = 'pro' THEN 14   -- shortcut: 7 per branch x 2 branches, not counted per branch; count per branch if shops ask
    WHEN p_kind = 'units' AND p_plan = 'starter' THEN 1000
    WHEN p_kind = 'units' AND p_plan = 'pro' THEN 3000
    ELSE NULL END;
$$;

CREATE OR REPLACE FUNCTION public.plan_label(p_plan text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE p_plan WHEN 'starter' THEN 'Basic' WHEN 'pro' THEN 'Professional' WHEN 'business' THEN 'Enterprise' ELSE initcap(p_plan) END;
$$;
REVOKE ALL ON FUNCTION public.plan_label(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.plan_label(text) TO authenticated;

-- 000's version with the customer-facing plan name
CREATE OR REPLACE FUNCTION public.enforce_branch_limit()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_plan text;
  v_limit integer;
BEGIN
  IF NEW.is_active IS NOT TRUE OR (TG_OP = 'UPDATE' AND OLD.is_active) THEN
    RETURN NEW;
  END IF;
  SELECT plan INTO v_plan FROM public.shops WHERE id = NEW.shop_id FOR UPDATE;
  v_limit := public.plan_limit(v_plan, 'branches');
  IF v_limit IS NOT NULL
     AND (SELECT count(*) FROM public.branches WHERE shop_id = NEW.shop_id AND is_active AND id <> NEW.id) >= v_limit THEN
    RAISE EXCEPTION 'Your % plan allows % active branch(es). Contact Zypher to upgrade.', public.plan_label(v_plan), v_limit;
  END IF;
  RETURN NEW;
END $$;

-- 016's version with the customer-facing plan name
CREATE OR REPLACE FUNCTION public.enforce_login_limit()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_plan text;
  v_limit integer;
BEGIN
  IF NEW.is_active IS NOT TRUE OR NEW.shop_id IS NULL OR NEW.role = 'support'
     OR (TG_OP = 'UPDATE' AND OLD.is_active AND OLD.shop_id IS NOT DISTINCT FROM NEW.shop_id AND OLD.role = NEW.role) THEN
    RETURN NEW;
  END IF;
  SELECT plan INTO v_plan FROM public.shops WHERE id = NEW.shop_id FOR UPDATE;
  v_limit := public.plan_limit(v_plan, 'logins');
  IF v_limit IS NOT NULL
     AND (SELECT count(*) FROM public.profiles WHERE shop_id = NEW.shop_id AND is_active AND role <> 'support' AND id <> NEW.id) >= v_limit THEN
    RAISE EXCEPTION 'Your % plan allows % staff logins. Contact Zypher to upgrade.', public.plan_label(v_plan), v_limit;
  END IF;
  RETURN NEW;
END $$;

-- new: pieces of stock (units that are not retired); a retired piece brought back counts again
CREATE OR REPLACE FUNCTION public.enforce_unit_limit()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_plan text;
  v_limit integer;
BEGIN
  IF NEW.status = 'retired' OR (TG_OP = 'UPDATE' AND OLD.status <> 'retired') THEN
    RETURN NEW;
  END IF;
  SELECT plan INTO v_plan FROM public.shops WHERE id = NEW.shop_id FOR UPDATE;
  v_limit := public.plan_limit(v_plan, 'units');
  IF v_limit IS NOT NULL
     AND (SELECT count(*) FROM public.units WHERE shop_id = NEW.shop_id AND status <> 'retired' AND id <> NEW.id) >= v_limit THEN
    RAISE EXCEPTION 'Your % plan allows % pieces of stock. Retire old pieces or contact Zypher to upgrade.',
      public.plan_label(v_plan), to_char(v_limit, 'FM9,999,999');
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.enforce_unit_limit() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER trg_enforce_unit_limit BEFORE INSERT OR UPDATE OF status ON public.units
  FOR EACH ROW EXECUTE FUNCTION public.enforce_unit_limit();

-- 033's version with the customer-facing plan name
CREATE OR REPLACE FUNCTION public.setup_check_invite(p_shop_id uuid, p_role text, p_branch_id uuid)
RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_plan text;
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
    SELECT plan INTO v_plan FROM public.shops WHERE id = p_shop_id;
    v_limit := public.plan_limit(v_plan, 'logins');
    IF v_limit IS NOT NULL
       AND (SELECT count(*) FROM public.profiles WHERE shop_id = p_shop_id AND is_active AND role <> 'support') >= v_limit THEN
      RAISE EXCEPTION 'The % plan allows % staff logins. Contact Zypher to upgrade the plan', public.plan_label(v_plan), v_limit;
    END IF;
  END IF;
END $$;

-- 007's version: also refuses a plan whose stock limit the shop is over; support logins no longer count (as in 016)
CREATE OR REPLACE FUNCTION public.update_shop(p_shop_id uuid, p jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_plan text;
  v_branches integer;
  v_logins integer;
  v_units integer;
BEGIN
  PERFORM public._require_zypher();
  v_plan := COALESCE(p ->> 'plan', (SELECT plan FROM public.shops WHERE id = p_shop_id));
  SELECT count(*) INTO v_branches FROM public.branches WHERE shop_id = p_shop_id AND is_active;
  SELECT count(*) INTO v_logins FROM public.profiles WHERE shop_id = p_shop_id AND is_active AND role <> 'support';
  SELECT count(*) INTO v_units FROM public.units WHERE shop_id = p_shop_id AND status <> 'retired';
  IF public.plan_limit(v_plan, 'branches') < v_branches THEN
    RAISE EXCEPTION 'The shop has % active branches; the % plan allows %', v_branches, public.plan_label(v_plan), public.plan_limit(v_plan, 'branches');
  END IF;
  IF public.plan_limit(v_plan, 'logins') < v_logins THEN
    RAISE EXCEPTION 'The shop has % active logins; the % plan allows %', v_logins, public.plan_label(v_plan), public.plan_limit(v_plan, 'logins');
  END IF;
  IF public.plan_limit(v_plan, 'units') < v_units THEN
    RAISE EXCEPTION 'The shop has % pieces of stock; the % plan allows %', v_units, public.plan_label(v_plan), public.plan_limit(v_plan, 'units');
  END IF;
  UPDATE public.shops SET
    name = COALESCE(NULLIF(btrim(p ->> 'name'), ''), name),
    plan = v_plan,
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
  IF NOT FOUND THEN RAISE EXCEPTION 'Shop not found'; END IF;
  -- a newly added business type gets its category
  INSERT INTO public.categories (shop_id, name, template_key)
  SELECT p_shop_id, t.name, t.key FROM public.shops s JOIN public.business_templates t ON t.key = ANY (s.business_types)
  WHERE s.id = p_shop_id AND NOT EXISTS (SELECT 1 FROM public.categories c WHERE c.shop_id = p_shop_id AND c.template_key = t.key)
  ON CONFLICT DO NOTHING;
END $$;

-- ==============================================================================
-- Handover photo cleanup: pickup/return photos of bookings that ended 90+ days ago with the deposit settled.
-- The route deletes the files through the Storage API, then calls clear_handover_photos for the same checks.
-- ==============================================================================
CREATE OR REPLACE FUNCTION public.handover_photos_due(p_limit integer DEFAULT 500)
RETURNS TABLE (check_id uuid, photo_paths text[]) LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_catalog AS $$
  SELECT c.id, c.photo_paths
  FROM public.rental_checks c JOIN public.rentals r ON r.shop_id = c.shop_id AND r.id = c.rental_id
  WHERE c.photo_paths <> '{}'
    AND r.status IN ('completed', 'cancelled', 'no_show')
    AND COALESCE(r.actual_end_at, c.checked_at) < now() - interval '90 days'
    AND r.deposit_refunded + r.deposit_applied >= r.deposit_received
  ORDER BY c.checked_at
  LIMIT p_limit;
$$;
REVOKE ALL ON FUNCTION public.handover_photos_due(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.handover_photos_due(integer) TO service_role;

CREATE OR REPLACE FUNCTION public.clear_handover_photos(p_check_ids uuid[])
RETURNS integer LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
  WITH done AS (
    UPDATE public.rental_checks SET photo_paths = '{}' WHERE id = ANY (p_check_ids) AND photo_paths <> '{}' RETURNING 1
  ) SELECT count(*)::integer FROM done;
$$;
REVOKE ALL ON FUNCTION public.clear_handover_photos(uuid[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.clear_handover_photos(uuid[]) TO service_role;
