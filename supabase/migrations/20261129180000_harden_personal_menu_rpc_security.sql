-- Run menu selection and course-progress RPCs as the caller so RLS
-- remains the primary data-access boundary. The final day transition delegates
-- to the existing owner-checked status RPC for history and shopping cleanup.

ALTER FUNCTION public.set_personal_menu_recipe_shopping_selected(uuid, uuid, boolean)
  SECURITY INVOKER;

CREATE OR REPLACE FUNCTION public.mark_personal_menu_recipe_cooked(
  p_plan_id uuid, p_recipe_id uuid
) RETURNS boolean
LANGUAGE plpgsql
SECURITY INVOKER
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
  SET decision_value = metadata::text, updated_at = now()
  WHERE id = p_plan_id AND user_id = uid;

  IF coalesce(all_cooked, false) THEN
    IF NOT public.update_personal_today_status(p_plan_id, 'cooked') THEN
      RAISE EXCEPTION 'Tagesentscheidung konnte nicht abgeschlossen werden.';
    END IF;
  END IF;
  RETURN true;
END;
$function$;

ALTER FUNCTION public.mark_personal_menu_recipe_cooked(uuid, uuid)
  SECURITY INVOKER;
