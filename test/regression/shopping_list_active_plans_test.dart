import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('shopping lists only show days with active recipe decisions', () {
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();

    expect(page, contains('List<DateTime> get _activeDays'));
    expect(page, contains('if (activeDays.isEmpty)'));
    expect(page, contains('for (final day in activeDays)'));
    expect(page, contains('_plans[i].any((plan) => plan.isRecipe)'));
    expect(page, contains('_items.any((item) => item.planId == plan.id)'));
    expect(page, contains('selectedPlanIds.contains(item.planId)'));
  });

  test('planned recipe dates remain visible even if shopping rows are missing', () {
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();

    expect(page, contains('Keep a planned recipe date visible even if its shopping rows'));
    expect(page, contains('_plans[i].any((plan) => plan.isRecipe)'));
    expect(page, contains('final personalDays = await _repo.plannedShoppingDates();'));
    expect(page, contains('sharedPlanIds.add(id);'));
    expect(page.indexOf('sharedPlanIds.add(id);'), lessThan(page.indexOf('if (dayPlans.any((plan) => plan.id == id)) continue;')));
  });

  test('ingredient search is removed and shopping content uses opaque surfaces', () {
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();

    expect(page, isNot(contains('Zutaten suchen')));
    expect(page, isNot(contains('_searchController')));
    expect(page, contains('AppSurface('));
    expect(page, contains('color: AppDesign.surface'));
    expect(page, contains('surfaceTintColor: Colors.transparent'));
    expect(page, contains("table: 'personal_today_plans'"));
    expect(page, contains("table: 'shopping_items'"));
    expect(page, contains('_handleShoppingItemRealtime(payload)'));
    expect(page, contains('_sharedPlanIds\n          ..clear()\n          ..addAll(sharedPlanIds);'));
    expect(page, contains('checked: checked,'));
    expect(page, contains('BorderSide('));
    expect(page, contains('Icons.people_alt_rounded'));
    expect(page, contains('color: AppDesign.iconGold'));
    expect(page, contains('load(showLoading: false)'));
    final collaboration = File('lib/data/repositories/collaboration_repository.dart').readAsStringSync();
    expect(collaboration, contains('food_id,shared_recipe_plan_id,foods(category)'));
  });

  test('day rows show only the date and checked ingredients are struck through', () {
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();

    expect(page, contains('return date;'));
    expect(page, isNot(contains('Zutatenpositionen')));
    expect(page, isNot(contains('geplante Rezepte ·')));
    expect(page, contains('TextDecoration.lineThrough'));
    expect(page, contains("const Text('Einkaufsliste erledigen')"));
    expect(page, contains('_repo.completeShoppingList'));
  });


  test('completed shopping days remain visible and can be reopened', () {
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();

    expect(page, contains('_items.any((item) => item.planId == plan.id)'));
    expect(page, contains('_selected.removeWhere((key) =>'));
    expect(page, contains('!_isDayCompleted(day)'));
    expect(page, contains('onChanged: (value) => setState(() {'));
    expect(page, contains('value: _selected.contains(_key(day))'));
    expect(page, contains("'\${selectedDays.length} von \${activeDays.length} Tagen ausgewählt'"));
    expect(page, contains('await load(showLoading: false);'));
    expect(page, contains('_isDayCompleted(day)'));
    expect(page, contains("const Text('Erledigt')"));
    expect(page, isNot(contains('_repo.deleteShoppingItem(item.id)')));
  });

  test('shopping list loads every planned recipe date instead of a fixed three-day window', () {
    final repository = File('lib/data/repositories/personal_today_repository.dart').readAsStringSync();
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();

    expect(repository, contains('Future<List<DateTime>> plannedShoppingDates()'));
    expect(repository, contains(".eq('decision_type', 'recipe')"));
    expect(repository, contains(".eq('status', 'planned')"));
    expect(repository, contains(".gte('plan_date', today)"));
    expect(page, contains('final personalDays = await _repo.plannedShoppingDates();'));
    expect(page, contains('_days = days;'));
    expect(page, isNot(contains('List.generate(3')));
    expect(page, isNot(contains('new three-day view')));
  });

  test('shopping list completion requires every aggregated ingredient to be checked', () {
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();

    expect(page, contains('items.any((item) => !item.checked)'));
    expect(page, contains('aggregated.isNotEmpty && aggregated.every((item) => item.checked)'));
    expect(page, contains('onPressed: _completingList || !canCompleteList'));
    expect(page, contains('Hake zuerst alle Zutaten ab, um die Einkaufsliste abzuschließen.'));
  });

  test('cancelled personal decisions clean up their shopping items in the database', () {
    final migration = File('supabase/migrations/20261011190000_cleanup_cancelled_plan_shopping_items.sql')
        .readAsStringSync();

    expect(migration, contains('cleanup_personal_plan_shopping_items'));
    expect(migration, contains("NEW.status = 'cancelled'"));
    expect(migration, contains('DELETE FROM public.shopping_items'));
    expect(migration, contains('personal_today_plan_id = OLD.id'));
    expect(migration, contains('REVOKE ALL ON FUNCTION'));
  });
  test('accepted shared recipes are represented in the unified shopping list', () {
    final repository = File('lib/data/repositories/personal_today_repository.dart').readAsStringSync();
    final collaboration = File('lib/data/repositories/collaboration_repository.dart').readAsStringSync();
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();

    expect(repository, contains("from('decision_shares')"));
    expect(repository, contains("map['is_shared_accepted'] = effectiveShares.any"));
    expect(page, contains('Keep accepted shared-decision plans as a fallback'));
    expect(collaboration, contains('Future<List<Map<String, dynamic>>> sharedRecipePlans({DateTime? fromDate})'));
    expect(page, contains('_collaboration.sharedRecipePlans('));
    expect(page, contains('recipe[\'image_url\']?.toString()'));
    expect(page, contains('sharedPlanIds.add(id)'));
    expect(page, contains('final sharedPlanIds = <String>{}'));
    expect(page, contains('Icons.people_alt_rounded'));
  });

  test('shopping list reserves space above the persistent bottom navigation', () {
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();

    expect(page, contains('padding: const EdgeInsets.fromLTRB(16, 12, 16, 120),'));
  });

  test('shared serving controls update servings without replacing the selected recipe', () {
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();
    final collaboration = File('lib/data/repositories/collaboration_repository.dart').readAsStringSync();

    expect(page, contains('_collaboration.updateSharedRecipePlanServings(plan.id, servings)'));
    expect(page, isNot(contains('_collaboration.replaceSharedRecipePlan(plan.id, plan.recipeId!, servings: servings)')));
    expect(collaboration, contains("rpc('update_shared_recipe_plan_servings'"));
  });

  test('shared recipe plans load their current serving count, not the original recipe count', () {
    final collaboration = File('lib/data/repositories/collaboration_repository.dart').readAsStringSync();
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();

    expect(collaboration, contains(".select('id,recipe_id,status,plan_date,servings,shopping_list_completed_at,recipes(name,description,servings,image_url,image_path)')"));
    expect(page, contains("(shared['servings'] as num?)?.toInt() ?? (recipe['servings'] as num?)?.toInt() ?? 2"));
  });

  test('serving count cannot drop below one and has no UI upper cap', () {
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();

    expect(page, contains('if (servings < 1) return;'));
    expect(page, contains('onPressed: () => _updatePlanServings(plan, plan.servings + 1)'));
    expect(page, isNot(contains('plan.servings >= 12')));
  });

  test('shopping realtime subscription reconnects and reloads after subscribing', () {
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();

    expect(page, contains('RealtimeSubscribeStatus.subscribed'));
    expect(page, contains('RealtimeSubscribeStatus.channelError'));
    expect(page, contains('RealtimeSubscribeStatus.timedOut'));
    expect(page, contains('RealtimeSubscribeStatus.closed'));
    expect(page, contains('_scheduleRealtimeReload();'));
    expect(page, contains('_realtimeSubscriptionGeneration'));
    expect(page, contains('identical(_channel, channel)'));
    expect(page, contains('if (_realtimeRetryTimer?.isActive ?? false) return;'));
    expect(page, contains('await client.removeChannel(channel)'));
    expect(page, contains('Invalidate pending Realtime callbacks/retries before tearing down the page.'));
  });

  test('shared shopping list completion does not complete the shared day decision', () {
    final page = File('lib/features/shared/multi_day_shopping_list_page.dart').readAsStringSync();
    final collaboration = File('lib/data/repositories/collaboration_repository.dart').readAsStringSync();
    final migration = File('supabase/migrations/20261030113000_shared_shopping_list_completion_lifecycle.sql').readAsStringSync();

    expect(page, contains('_collaboration.completeSharedShoppingList(id)'));
    expect(page, isNot(contains("_collaboration.updateSharedRecipeStatus(id, 'cooked')")));
    expect(page, contains("shoppingListCompletedAt: shared['shopping_list_completed_at']"));
    expect(collaboration, contains("rpc('complete_shared_shopping_list'"));
    expect(migration, contains('shopping_list_completed_at'));
    expect(migration, contains('CREATE OR REPLACE FUNCTION public.complete_shared_shopping_list'));
    expect(migration, isNot(contains("SET status = 'cooked'")));
  });

}
