-- Multi-course personal menus: each course owns its shopping selection and cooking progress.
-- Keep the existing plan row as the day-level decision. A partial course completion
-- must not complete the day or clear the remaining courses' shopping rows.

-- Allow ingredient rows to retain their originating menu course.
ALTER TABLE public.shopping_items
  DROP CONSTRAINT IF EXISTS shopping_items_source_check;
ALTER TABLE public.shopping_items
  ADD CONSTRAINT shopping_items_source_check
  CHECK (source = ANY (ARRAY['recipe'::text, 'manual'::text, 'menu:starter'::text, 'menu:dessert'::text]));

CREATE OR REPLACE FUNCTION public.ensure_personal_recipe_shopping_items(p_plan_id uuid)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  uid uuid := auth.uid();
  plan_row public.personal_today_plans%ROWTYPE;
  base_servings integer;
  inserted_count integer := 0;
  course_row record;
  course_source text;
  course_selected boolean;
  added integer;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Keine Supabase-Sitzung vorhanden.'; END IF;

  SELECT * INTO plan_row
  FROM public.personal_today_plans
  WHERE id = p_plan_id AND user_id = uid
    AND status = 'planned' AND decision_type = 'recipe' AND recipe_id IS NOT NULL
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Kein aktiver persönlicher Rezeptplan gefunden.'; END IF;

  -- Main recipe is selected by default. The metadata flag is only used when
  -- explicitly changed from the shopping list.
  IF coalesce((CASE WHEN left(trim(coalesce(plan_row.decision_value, '')), 1) = '{'
                    THEN (plan_row.decision_value::jsonb ->> 'main_selected')::boolean
                    ELSE true END), true) THEN
    SELECT greatest(coalesce(r.servings, 1), 1) INTO base_servings
    FROM public.recipes r WHERE r.id = plan_row.recipe_id;
    IF base_servings IS NULL THEN RAISE EXCEPTION 'Hauptrezept ist nicht verfügbar.'; END IF;

    INSERT INTO public.shopping_items(personal_today_plan_id, food_id, name, quantity, unit, source)
    SELECT plan_row.id, ingredients.food_id, ingredients.name,
      round((coalesce(ingredients.quantity, 0) * plan_row.servings::numeric / base_servings::numeric)::numeric, 2),
      ingredients.unit, 'recipe'
    FROM (
      SELECT ri.recipe_id, ri.food_id, ri.name, min(ri.unit) AS unit,
             sum(coalesce(ri.quantity, 0)) AS quantity
      FROM public.recipe_ingredients ri
      WHERE ri.recipe_id = plan_row.recipe_id
      GROUP BY ri.recipe_id, ri.food_id, ri.name, lower(coalesce(ri.unit, ''))
    ) ingredients
    WHERE NOT EXISTS (
      SELECT 1 FROM public.shopping_items si
      WHERE si.personal_today_plan_id = plan_row.id AND si.source = 'recipe'
        AND si.name = ingredients.name
        AND coalesce(si.food_id::text, '') = coalesce(ingredients.food_id::text, '')
        AND lower(coalesce(si.unit, '')) = lower(coalesce(ingredients.unit, ''))
    );
    GET DIAGNOSTICS added = ROW_COUNT;
    inserted_count := inserted_count + added;
  END IF;

  IF left(trim(coalesce(plan_row.decision_value, '')), 1) = '{' THEN
    FOR course_row IN
      SELECT value AS course
      FROM jsonb_array_elements(coalesce(plan_row.decision_value::jsonb -> 'courses', '[]'::jsonb))
    LOOP
      course_selected := coalesce((course_row.course ->> 'selected')::boolean, true);
      IF NOT course_selected THEN CONTINUE; END IF;
      course_source := 'menu:' || coalesce(course_row.course ->> 'course', 'course');
      SELECT greatest(coalesce(r.servings, 1), 1) INTO base_servings
      FROM public.recipes r
      WHERE r.id = (course_row.course ->> 'recipe_id')::uuid;
      IF base_servings IS NULL THEN CONTINUE; END IF;

      INSERT INTO public.shopping_items(personal_today_plan_id, food_id, name, quantity, unit, source)
      SELECT plan_row.id, ingredients.food_id, ingredients.name,
        round((coalesce(ingredients.quantity, 0) * plan_row.servings::numeric / base_servings::numeric)::numeric, 2),
        ingredients.unit, course_source
      FROM (
        SELECT ri.recipe_id, ri.food_id, ri.name, min(ri.unit) AS unit,
               sum(coalesce(ri.quantity, 0)) AS quantity
        FROM public.recipe_ingredients ri
        WHERE ri.recipe_id = (course_row.course ->> 'recipe_id')::uuid
        GROUP BY ri.recipe_id, ri.food_id, ri.name, lower(coalesce(ri.unit, ''))
      ) ingredients
      WHERE NOT EXISTS (
        SELECT 1 FROM public.shopping_items si
        WHERE si.personal_today_plan_id = plan_row.id AND si.source = course_source
          AND si.name = ingredients.name
          AND coalesce(si.food_id::text, '') = coalesce(ingredients.food_id::text, '')
          AND lower(coalesce(si.unit, '')) = lower(coalesce(ingredients.unit, ''))
      );
      GET DIAGNOSTICS added = ROW_COUNT;
      inserted_count := inserted_count + added;
    END LOOP;
  END IF;

  RETURN inserted_count;
END;
$function$;

REVOKE ALL ON FUNCTION public.ensure_personal_recipe_shopping_items(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ensure_personal_recipe_shopping_items(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.set_personal_menu_recipe_shopping_selected(
  p_plan_id uuid, p_recipe_id uuid, p_selected boolean
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  uid uuid := auth.uid();
  plan_row public.personal_today_plans%ROWTYPE;
  course_index integer;
  course_name text;
  item_source text;
  base_servings integer;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Keine Supabase-Sitzung vorhanden.'; END IF;
  SELECT * INTO plan_row FROM public.personal_today_plans
  WHERE id = p_plan_id AND user_id = uid AND status = 'planned'
    AND decision_type = 'recipe' AND recipe_id IS NOT NULL
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Kein aktiver persönlicher Rezeptplan gefunden.'; END IF;

  IF plan_row.recipe_id = p_recipe_id THEN
    UPDATE public.personal_today_plans
    SET decision_value = jsonb_set(
      CASE WHEN left(trim(coalesce(decision_value, '')), 1) = '{'
           THEN decision_value::jsonb ELSE '{"type":"fatzomat_menu","version":1,"courses":[]}'::jsonb END,
      '{main_selected}', to_jsonb(p_selected), true
    )::text,
    updated_at = now()
    WHERE id = p_plan_id;
    item_source := 'recipe';
  ELSE
    SELECT (ordinality - 1)::integer, coalesce(value ->> 'course', 'course')
      INTO course_index, course_name
    FROM jsonb_array_elements(
      CASE WHEN left(trim(coalesce(plan_row.decision_value, '')), 1) = '{'
           THEN coalesce(plan_row.decision_value::jsonb -> 'courses', '[]'::jsonb)
           ELSE '[]'::jsonb END
    ) WITH ORDINALITY
    WHERE value ->> 'recipe_id' = p_recipe_id::text
    LIMIT 1;
    IF course_index IS NULL THEN RAISE EXCEPTION 'Dieses Rezept gehört nicht zum Tagesmenü.'; END IF;

    UPDATE public.personal_today_plans
    SET decision_value = jsonb_set(
      decision_value::jsonb,
      ARRAY['courses', course_index::text, 'selected'],
      to_jsonb(p_selected), true
    )::text,
    updated_at = now()
    WHERE id = p_plan_id;
    item_source := 'menu:' || course_name;
  END IF;

  IF NOT p_selected THEN
    DELETE FROM public.shopping_items
    WHERE personal_today_plan_id = p_plan_id AND source = item_source;
    RETURN true;
  END IF;

  SELECT greatest(coalesce(r.servings, 1), 1) INTO base_servings
  FROM public.recipes r WHERE r.id = p_recipe_id;
  IF base_servings IS NULL THEN RAISE EXCEPTION 'Rezept ist nicht verfügbar.'; END IF;

  INSERT INTO public.shopping_items(personal_today_plan_id, food_id, name, quantity, unit, source)
  SELECT p_plan_id, ri.food_id, ri.name,
    round((coalesce(ri.quantity, 0) * plan_row.servings::numeric / base_servings::numeric)::numeric, 2),
    ri.unit, item_source
  FROM (
    SELECT food_id, name, min(unit) AS unit, sum(coalesce(quantity, 0)) AS quantity
    FROM public.recipe_ingredients
    WHERE recipe_id = p_recipe_id
    GROUP BY food_id, name, lower(coalesce(unit, ''))
  ) ri
  WHERE NOT EXISTS (
    SELECT 1 FROM public.shopping_items si
    WHERE si.personal_today_plan_id = p_plan_id AND si.source = item_source
      AND si.name = ri.name
      AND coalesce(si.food_id::text, '') = coalesce(ri.food_id::text, '')
      AND lower(coalesce(si.unit, '')) = lower(coalesce(ri.unit, ''))
  );
  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.set_personal_menu_recipe_shopping_selected(uuid, uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_personal_menu_recipe_shopping_selected(uuid, uuid, boolean) TO authenticated;

-- Recalculate all selected courses when the serving count changes.
CREATE OR REPLACE FUNCTION public.update_personal_plan_servings(
  p_plan_id uuid, p_servings integer
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  uid uuid := auth.uid();
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Keine Supabase-Sitzung vorhanden.'; END IF;
  IF p_servings < 1 OR p_servings > 12 THEN RAISE EXCEPTION 'Ungültige Personenzahl.'; END IF;

  UPDATE public.personal_today_plans
  SET servings = p_servings, updated_at = now()
  WHERE id = p_plan_id AND user_id = uid
    AND plan_date >= current_date AND status = 'planned'
    AND decision_type = 'recipe' AND recipe_id IS NOT NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'Persönlicher Rezeptplan ist nicht verfügbar.'; END IF;

  DELETE FROM public.shopping_items
  WHERE personal_today_plan_id = p_plan_id
    AND (source = 'recipe' OR source LIKE 'menu:%');

  PERFORM public.ensure_personal_recipe_shopping_items(p_plan_id);
  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.update_personal_plan_servings(uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_personal_plan_servings(uuid, integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.mark_personal_menu_recipe_cooked(
  p_plan_id uuid, p_recipe_id uuid
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  uid uuid := auth.uid();
  plan_row public.personal_today_plans%ROWTYPE;
  metadata jsonb;
  cooked_ids jsonb;
  all_recipe_ids jsonb;
  all_cooked boolean;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Keine Supabase-Sitzung vorhanden.'; END IF;
  SELECT * INTO plan_row
  FROM public.personal_today_plans
  WHERE id = p_plan_id AND user_id = uid
    AND plan_date = current_date AND status = 'planned'
    AND decision_type = 'recipe' AND recipe_id IS NOT NULL
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Persönlicher Tagesplan ist nicht verfügbar.'; END IF;

  metadata := CASE WHEN left(trim(coalesce(plan_row.decision_value, '')), 1) = '{'
                   THEN plan_row.decision_value::jsonb
                   ELSE '{"type":"fatzomat_menu","version":1,"courses":[]}'::jsonb END;
  all_recipe_ids := jsonb_build_array(plan_row.recipe_id::text) ||
    coalesce((SELECT jsonb_agg(course ->> 'recipe_id')
              FROM jsonb_array_elements(coalesce(metadata -> 'courses', '[]'::jsonb)) course
              WHERE coalesce(course ->> 'recipe_id', '') <> ''), '[]'::jsonb);
  IF NOT (all_recipe_ids ? p_recipe_id::text) THEN
    RAISE EXCEPTION 'Dieses Rezept gehört nicht zum Tagesmenü.';
  END IF;

  cooked_ids := coalesce(metadata -> 'cooked_recipe_ids', '[]'::jsonb);
  IF NOT (cooked_ids ? p_recipe_id::text) THEN
    cooked_ids := cooked_ids || jsonb_build_array(p_recipe_id::text);
  END IF;
  metadata := jsonb_set(metadata, '{cooked_recipe_ids}', cooked_ids, true);
  SELECT bool_and(cooked_ids ? recipe_id)
  INTO all_cooked
  FROM jsonb_array_elements_text(all_recipe_ids) AS recipe_ids(recipe_id);

  UPDATE public.personal_today_plans
  SET decision_value = metadata::text,
      status = CASE WHEN coalesce(all_cooked, false) THEN 'cooked' ELSE 'planned' END,
      updated_at = now()
  WHERE id = p_plan_id;

  IF coalesce(all_cooked, false) THEN
    DELETE FROM public.shopping_items WHERE personal_today_plan_id = p_plan_id;
    INSERT INTO public.personal_decision_history(user_id, plan_id, recipe_id, action, source)
    VALUES(uid, p_plan_id, plan_row.recipe_id, 'status_changed', 'today');
  END IF;
  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.mark_personal_menu_recipe_cooked(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mark_personal_menu_recipe_cooked(uuid, uuid) TO authenticated;
