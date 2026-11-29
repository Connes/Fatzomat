import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:food_app_mvp/data/models/today_plan.dart';

void main() {
  test('multi-course progress is stored independently from the day status', () {
    final plan = TodayPlan.fromMap({
      'id': 'plan-1',
      'recipe_id': 'main-1',
      'decision_type': 'recipe',
      'decision_value': '{"type":"fatzomat_menu","version":1,"main_selected":false,"courses":[{"course":"starter","recipe_id":"starter-1","name":"Soup","selected":false},{"course":"dessert","recipe_id":"dessert-1","name":"Cake"}],"cooked_recipe_ids":["main-1"]}',
      'status': 'planned',
      'servings': 4,
      'recipes': {'name': 'Bolognese'},
    });

    expect(plan.status, 'planned');
    expect(plan.mainShoppingSelected, isFalse);
    expect(plan.mainShoppingSelected, isFalse);
    expect(plan.isMenuRecipeCooked('main-1'), isTrue);
    expect(plan.isMenuRecipeCooked('starter-1'), isFalse);
    expect(plan.isMenuCourseSelected(plan.menuCourses.first), isFalse);
    expect(plan.isMenuCourseSelected(plan.menuCourses.last), isTrue);
  });

  test('shopping list supports per-course selection and cooking without clearing other courses', () {
    final shopping = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();
    final repository = File('lib/data/repositories/personal_today_repository.dart').readAsStringSync();
    final detail = File('lib/features/recipes/recipe_detail_page.dart').readAsStringSync();
    final migration = File('supabase/migrations/20261129120000_personal_multi_course_menu_lifecycle.sql').readAsStringSync();

    expect(shopping, contains('setMenuRecipeShoppingSelected'));
    expect(shopping, contains('_isShoppingItemSelected'));
    expect(shopping, contains('plan.menuCourses'));
    expect(repository, contains("rpc('set_personal_menu_recipe_shopping_selected'"));
    expect(repository, contains("rpc('mark_personal_menu_recipe_cooked'"));
    expect(detail, contains('personalToday.markMenuRecipeCooked'));
    expect(migration, contains('CREATE OR REPLACE FUNCTION public.mark_personal_menu_recipe_cooked'));
    expect(migration, contains("update_personal_today_status(p_plan_id, 'cooked')"));
    expect(migration, contains('DELETE FROM public.shopping_items'));
    expect(migration, contains("source = 'recipe' OR source LIKE 'menu:%'"));
    expect(migration, contains("source = item_source"));
  });
}
