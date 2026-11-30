import 'dart:convert';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/app_exception.dart';
import '../../core/recipe_collection_events.dart';
import '../models/shopping_item.dart';
import '../models/today_plan.dart';
import '../models/personal_history_entry.dart';
import '../cache/offline_cache.dart';
import '../services/recipe_image_service.dart';

class PersonalTodayRepository {
  final SupabaseClient? _client;
  final OfflineCache? _offlineCache;

  SupabaseClient get client => _client ?? Supabase.instance.client;

  OfflineCache get offlineCache => _offlineCache ?? OfflineCache();

  PersonalTodayRepository({SupabaseClient? client, OfflineCache? offlineCache})
      : _client = client,
        _offlineCache = offlineCache;

  Future<TodayPlan?> todayPlan({DateTime? date}) async {
    final planDate = _dateOnly(date ?? DateTime.now());
    final userId = client.auth.currentUser?.id;
    if (userId == null) {
      // The offline cache only represents the current day. Never display that
      // cached decision while browsing a different date.
      if (planDate != _dateOnly(DateTime.now())) return null;
      final cached = await offlineCache.readToday();
      return cached == null ? null : TodayPlan.fromMap(cached);
    }

    await _syncPendingDecision();

    try {
      final rows = await client
          .from('personal_today_plans')
          .select('id,recipe_id,decision_type,decision_value,plan_date,status,servings,created_at,recipes(name,description,servings,image_url,image_path)')
          .eq('user_id', userId)
          .eq('plan_date', planDate)
          .eq('status', 'planned')
          .order('created_at', ascending: false)
          .limit(1);
      if (rows.isEmpty) return null;
      final map = Map<String, dynamic>.from(rows.first);
      final sentShare = await client
          .from('decision_shares')
          .select('id,accepted_at,cancelled_at,push_delivered_at')
          .eq('sender_id', userId)
          .eq('source_plan_id', map['id'].toString())
          .eq('message_type', 'share')
          .isFilter('cancelled_at', null)
          .limit(1)
          .maybeSingle();
      final receivedShare = await client
          .from('decision_shares')
          .select('id,accepted_at,accepted_plan_id,cancelled_at')
          .eq('recipient_id', userId)
          .eq('accepted_plan_id', map['id'].toString())
          .eq('message_type', 'share')
          .isFilter('cancelled_at', null)
          .limit(1)
          .maybeSingle();
      final sentShareDelivered = sentShare?['push_delivered_at'] != null;
      final share = sentShareDelivered ? sentShare : receivedShare;
      map['is_shared'] = sentShareDelivered || receivedShare != null;
      map['is_shared_accepted'] = share?['accepted_at'] != null;
      await _resolveNestedRecipeImage(map);
      return TodayPlan.fromMap(map);
    } catch (_) {
      // A single cached plan has no date key, so it is safe only for Today.
      if (planDate == _dateOnly(DateTime.now())) {
        final cached = await offlineCache.readToday();
        if (cached != null) return TodayPlan.fromMap(cached);
      }
      rethrow;
    }
  }

  /// Finds the next day with an active personal decision (status = planned).
  ///
  /// Forward navigation only considers dates after [fromDate]. Backward
  /// navigation never goes before today and falls back to today when there is
  /// no earlier open decision, keeping Today as the navigation boundary.
  Future<DateTime?> nextOpenDecisionDate({
    required DateTime fromDate,
    required bool forward,
  }) async {
    final userId = client.auth.currentUser?.id;
    if (userId == null) return null;

    final todayDate = DateTime.now();
    final today = _dateOnly(todayDate);
    final from = _dateOnly(fromDate);
    if (!forward && from.compareTo(today) <= 0) return null;

    final dynamic row;
    if (forward) {
      row = await client
          .from('personal_today_plans')
          .select('plan_date')
          .eq('user_id', userId)
          .eq('status', 'planned')
          .gt('plan_date', from)
          .order('plan_date', ascending: true)
          .limit(1)
          .maybeSingle();
    } else {
      row = await client
          .from('personal_today_plans')
          .select('plan_date')
          .eq('user_id', userId)
          .eq('status', 'planned')
          .gte('plan_date', today)
          .lt('plan_date', from)
          .order('plan_date', ascending: false)
          .limit(1)
          .maybeSingle();
      if (row == null) return DateTime(todayDate.year, todayDate.month, todayDate.day);
    }

    if (row == null) return null;
    final rawDate = row['plan_date']?.toString();
    if (rawDate == null || rawDate.isEmpty) return null;
    final parsed = DateTime.tryParse(rawDate);
    return parsed == null ? null : DateTime(parsed.year, parsed.month, parsed.day);
  }

  Future<String> selectRecipeForToday(String recipeId, {int? servings, DateTime? date, bool replaceExisting = false}) async {
    if (client.auth.currentUser == null) throw const AuthenticationException();
    if (recipeId.trim().isEmpty) throw StateError('Keine Recipe-ID vorhanden.');
    final planDate = _dateOnly(date ?? DateTime.now());
    // Use the date-aware RPC for every day, including today. It serializes
    // competing selections and rejects an already occupied day instead of
    // silently replacing the existing decision.
    final result = await client.rpc(
      replaceExisting ? 'replace_personal_plan_for_date' : 'set_personal_plan_for_date',
      params: {
      'p_plan_date': planDate,
      'p_decision_type': 'recipe',
      'p_recipe_id': recipeId,
      'p_servings': servings,
    });
    final id = result?.toString() ?? '';
    if (id.isEmpty) throw StateError('Der persönliche Tagesplan konnte nicht gespeichert werden.');
    // Ensure ingredients exist before the caller considers recipe selection
    // complete. The RPC is idempotent and preserves checked/manual edits.
    await ensurePersonalRecipeShoppingItems(id);
    // Notify persistent tabs immediately instead of depending on a realtime
    // round-trip to update their view of this decision.
    RecipeCollectionEvents.notifyChanged();
    return id;
  }


  Future<String> selectDecision({
    required String type,
    required String value,
    String? recipeId,
    int? servings,
    DateTime? date,
    bool replaceExisting = false,
  }) async {
    final normalizedType = type.trim();
    if (!{'recipe', 'order', 'dine_out', 'surprise'}.contains(normalizedType)) {
      throw StateError('Ungültige persönliche Entscheidung.');
    }
    if (normalizedType == 'recipe') {
      if (recipeId == null || recipeId.trim().isEmpty) throw StateError('Keine Recipe-ID vorhanden.');
      return selectRecipeForToday(recipeId, servings: servings, date: date, replaceExisting: replaceExisting);
    }
    if (value.trim().isEmpty) throw StateError('Die Auswahl darf nicht leer sein.');
    final localDecision = {
      'id': 'offline-${DateTime.now().millisecondsSinceEpoch}',
      'recipe_id': null,
      'decision_type': normalizedType,
      'decision_value': value.trim(),
      'status': 'planned',
      'servings': 1,
      'recipes': const <String, dynamic>{},
    };

    final planDate = _dateOnly(date ?? DateTime.now());
    final isToday = planDate == _dateOnly(DateTime.now());
    final connectivity = await Connectivity().checkConnectivity();
    if (connectivity.contains(ConnectivityResult.none)) {
      // The legacy offline cache has no date key. Never put a future plan in it.
      if (!isToday) throw StateError('Zukünftige Entscheidungen benötigen eine Verbindung.');
      await offlineCache.writeToday(localDecision);
      await offlineCache.writePendingTodayDecision({
        'decision_type': normalizedType,
        'decision_value': value.trim(),
      });
      return localDecision['id']!.toString();
    }

    if (client.auth.currentUser == null) throw const AuthenticationException();
    try {
      final result = replaceExisting
          ? await client.rpc('replace_personal_plan_for_date', params: {
              'p_plan_date': planDate,
              'p_decision_type': normalizedType,
              'p_decision_value': value.trim(),
            })
          : isToday
          ? await client.rpc('set_personal_today_decision', params: {
              'p_decision_type': normalizedType,
              'p_decision_value': value.trim(),
            })
          : await client.rpc('set_personal_plan_for_date', params: {
              'p_plan_date': planDate,
              'p_decision_type': normalizedType,
              'p_decision_value': value.trim(),
            });
      final id = result?.toString() ?? '';
      if (id.isEmpty) throw StateError('Die persönliche Entscheidung konnte nicht gespeichert werden.');
      await offlineCache.clearPendingTodayDecision();
      return id;
    } catch (_) {
      // Keep real server errors intact. Only a detected offline state gets the local fallback.
      rethrow;
    }
  }

  /// Returns every occupied day in an inclusive date range.
  ///
  /// Personal decisions include recipes, dining out and ordering. Active shared
  /// recipe plans are included as well, so the recipe picker cannot offer a day
  /// that is already committed in either planning view.
  Future<Map<String, String>> plannedDayLabels(
    DateTime start,
    DateTime end,
  ) async {
    final userId = client.auth.currentUser?.id;
    if (userId == null) throw const AuthenticationException();
    final startDate = _dateOnly(start);
    final endDate = _dateOnly(end);
    final labels = <String, String>{};

    final personalRows = await client
        .from('personal_today_plans')
        .select('id,plan_date,decision_type,decision_value,status,servings,recipes(name,servings)')
        .eq('user_id', userId)
        .gte('plan_date', startDate)
        .lte('plan_date', endDate)
        .eq('status', 'planned')
        .order('created_at', ascending: false);

    for (final row in personalRows) {
      final map = Map<String, dynamic>.from(row);
      final date = map['plan_date']?.toString();
      if (date == null || labels.containsKey(date)) continue;
      labels[date] = TodayPlan.fromMap(map).displayTitle;
    }

    // The shared-plan table is protected by RLS and returns only plans visible
    // to this user. Keep these days occupied even if the personal view has not
    // received its realtime refresh yet.
    final sharedRows = await client
        .from('shared_recipe_plans')
        .select('plan_date,status,recipes(name),created_at')
        .gte('plan_date', startDate)
        .lte('plan_date', endDate)
        .eq('status', 'planned')
        .order('created_at', ascending: false);

    for (final row in sharedRows) {
      final map = Map<String, dynamic>.from(row);
      final date = map['plan_date']?.toString();
      if (date == null || labels.containsKey(date)) continue;
      final recipe = map['recipes'] is Map
          ? Map<String, dynamic>.from(map['recipes'] as Map)
          : const <String, dynamic>{};
      final name = recipe['name']?.toString().trim() ?? '';
      labels[date] = name.isEmpty
          ? 'Gemeinsamer Essensplan'
          : 'Gemeinsam geplant · $name';
    }
    return labels;
  }

  /// Stores optional starter and dessert selections without discarding
  /// existing shopping choices or cooking progress for recipes that remain.
  Future<void> saveMenuCourses(String planId, List<Map<String, dynamic>> courses) async {
    final current = await client
        .from('personal_today_plans')
        .select('recipe_id,decision_value')
        .eq('id', planId)
        .maybeSingle();
    final currentValue = current?['decision_value']?.toString();
    Map<String, dynamic> previous = const {};
    if (currentValue != null && currentValue.trim().startsWith('{')) {
      try {
        final decoded = jsonDecode(currentValue);
        if (decoded is Map) previous = Map<String, dynamic>.from(decoded);
      } catch (_) {
        previous = const {};
      }
    }

    final previousCourses = <String, Map<String, dynamic>>{};
    final rawCourses = previous['courses'];
    if (rawCourses is List) {
      for (final raw in rawCourses.whereType<Map>()) {
        final course = Map<String, dynamic>.from(raw);
        final id = course['recipe_id']?.toString();
        if (id != null && id.isNotEmpty) previousCourses[id] = course;
      }
    }
    final selectedCourses = courses.map((course) {
      final id = course['recipe_id']?.toString() ?? '';
      final oldCourse = previousCourses[id];
      return <String, dynamic>{
        ...course,
        'selected': course['selected'] ?? oldCourse?['selected'] ?? true,
      };
    }).toList(growable: false);

    final retainedRecipeIds = <String>{
      if (current?['recipe_id'] != null) current!['recipe_id'].toString(),
      ...selectedCourses.map((course) => course['recipe_id'].toString()),
    };
    final previousCooked = previous['cooked_recipe_ids'];
    final cookedRecipeIds = previousCooked is List
        ? previousCooked.map((id) => id.toString()).where(retainedRecipeIds.contains).toList()
        : <String>[];

    final payload = courses.isEmpty
        ? null
        : <String, dynamic>{
            'type': 'fatzomat_menu',
            'version': 1,
            'main_selected': previous['main_selected'] != false,
            'cooked_recipe_ids': cookedRecipeIds,
            'courses': selectedCourses,
          };
    await client
        .from('personal_today_plans')
        .update({'decision_value': payload == null ? null : jsonEncode(payload)})
        .eq('id', planId);
    RecipeCollectionEvents.notifyChanged();
  }

  Future<bool> updateServings(String planId, int servings) async {
    if (servings < 1 || servings > 12) {
      throw ArgumentError.value(servings, 'servings', 'Muss zwischen 1 und 12 liegen.');
    }
    final result = await client.rpc('update_personal_plan_servings', params: {
      'p_plan_id': planId,
      'p_servings': servings,
    });
    return result == true;
  }

  Future<bool> removeTodayPlan(String planId) async {
    final result = await client.rpc('cancel_personal_today_plan', params: {'p_plan_id': planId});
    return result == true;
  }

  Future<void> completeShoppingList(String planId) async {
    final result = await client.rpc('complete_personal_shopping_list', params: {
      'p_plan_id': planId,
    });
    if (result != true) {
      throw StateError('Die Einkaufsliste konnte nicht als erledigt gespeichert werden.');
    }
  }

  Future<bool> setMenuRecipeShoppingSelected({
    required String planId,
    required String recipeId,
    required bool selected,
  }) async {
    final result = await client.rpc('set_personal_menu_recipe_shopping_selected', params: {
      'p_plan_id': planId,
      'p_recipe_id': recipeId,
      'p_selected': selected,
    });
    return result == true;
  }

  Future<bool> markMenuRecipeCooked({
    required String planId,
    required String recipeId,
  }) async {
    final result = await client.rpc('mark_personal_menu_recipe_cooked', params: {
      'p_plan_id': planId,
      'p_recipe_id': recipeId,
    });
    return result == true;
  }

  Future<bool> updateStatus(String planId, String status) async {
    final result = await client.rpc('update_personal_today_status', params: {
      'p_plan_id': planId,
      'p_status': status,
    });
    return result == true;
  }

  Future<String> replaceTodayPlan(String planId, String recipeId, {int? servings}) async {
    final current = await todayPlan();
    if (current == null || current.id != planId) {
      throw StateError('Persönlicher Tagesplan ist nicht mehr verfügbar.');
    }
    return selectRecipeForToday(recipeId, servings: servings);
  }


  Future<List<TodayPlan>> completedTodayPlans() async {
    final userId = client.auth.currentUser?.id;
    if (userId == null) return const [];
    final rows = await client
        .from('personal_today_plans')
        .select('id,recipe_id,decision_type,decision_value,plan_date,status,servings,created_at,recipes(name,description,servings,image_url,image_path)')
        .eq('user_id', userId)
        .eq('plan_date', _dateOnly(DateTime.now()))
        .eq('status', 'cooked')
        .order('updated_at', ascending: false);
    final maps = rows.map((row) => Map<String, dynamic>.from(row)).toList();
    for (final map in maps) {
      await _resolveNestedRecipeImage(map);
    }
    return maps.map(TodayPlan.fromMap).toList(growable: false);
  }

  /// Returns the planned decisions for a specific local calendar date.
  /// Kept separate from [todayPlan] because the database supports multiple
  /// decisions for a date and shopping must include every planned recipe.
  Future<List<TodayPlan>> plannedPlansForDate(DateTime date) async {
    final userId = client.auth.currentUser?.id;
    if (userId == null) {
      throw const AuthenticationException('Bitte melde dich erneut an, um deine Einkaufsliste zu laden.');
    }
    final rows = await client
        .from('personal_today_plans')
        .select('id,recipe_id,decision_type,decision_value,plan_date,status,servings,shopping_list_completed_at,created_at,recipes(name,description,servings,image_url,image_path)')
        .eq('user_id', userId)
        .eq('plan_date', _dateOnly(date))
        .inFilter('status', ['planned', 'cooked'])
        .order('created_at', ascending: true);
    final maps = rows.map((row) => Map<String, dynamic>.from(row)).toList();
    for (final map in maps) {
      await _resolveNestedRecipeImage(map);
      final planId = map['id'].toString();
      final activeShares = await client
          .from('decision_shares')
          .select('id,accepted_at,created_at,push_delivered_at')
          .or('source_plan_id.eq.$planId,accepted_plan_id.eq.$planId')
          .eq('message_type', 'share')
          .isFilter('cancelled_at', null)
          .order('created_at', ascending: false)
          .limit(10);
      final effectiveShares = activeShares.where((share) =>
          share['push_delivered_at'] != null || share['accepted_at'] != null).toList();
      map['is_shared'] = effectiveShares.isNotEmpty;
      map['is_shared_accepted'] = effectiveShares.any((share) => share['accepted_at'] != null);
    }
    return maps.map(TodayPlan.fromMap).toList(growable: false);
  }

  /// Repairs missing ingredient rows for a selected personal recipe plan.
  ///
  /// The database RPC is idempotent and only inserts ingredients that are
  /// missing. Existing checked items and user edits are deliberately preserved.
  Future<void> ensurePersonalRecipeShoppingItems(String planId) async {
    await client.rpc('ensure_personal_recipe_shopping_items', params: {
      'p_plan_id': planId,
    });
  }

  /// Returns today plus every future date with a planned personal recipe.
  /// The shopping list must not impose a fixed three-day window: users can plan
  /// meals arbitrarily far ahead, and their ingredients still need to be visible.
  Future<List<DateTime>> plannedShoppingDates() async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final userId = client.auth.currentUser?.id;
    if (userId == null) {
      throw const AuthenticationException('Bitte melde dich erneut an, um deine Einkaufsliste zu laden.');
    }

    final rows = await client
        .from('personal_today_plans')
        .select('plan_date')
        .eq('user_id', userId)
        .eq('decision_type', 'recipe')
        .eq('status', 'planned')
        .gte('plan_date', _dateOnly(today))
        .order('plan_date', ascending: true);

    final dates = <String, DateTime>{_dateOnly(today): today};
    for (final row in rows) {
      final rawDate = row['plan_date']?.toString();
      if (rawDate == null || rawDate.isEmpty) continue;
      final parsed = DateTime.tryParse(rawDate);
      if (parsed == null) continue;
      final date = DateTime(parsed.year, parsed.month, parsed.day);
      dates[_dateOnly(date)] = date;
    }
    final result = dates.values.toList()..sort((a, b) => a.compareTo(b));
    return result;
  }

  /// Loads persisted items for multiple selected day plans without changing
  /// their IDs or checked state. Aggregation is deliberately a presentation
  /// concern, so each source row can still be checked independently.
  Future<List<ShoppingItem>> shoppingItemsForPlans(Iterable<String> planIds) async {
    final ids = planIds.toSet().where((id) => id.trim().isNotEmpty).toList();
    if (ids.isEmpty) return const [];
    final rows = await client
        .from('shopping_items')
        .select('id,name,quantity,unit,checked,checked_by,food_id,source,personal_today_plan_id,foods(category)')
        .inFilter('personal_today_plan_id', ids)
        .order('name');
    return rows.map((row) => ShoppingItem.fromMap(Map<String, dynamic>.from(row))).toList(growable: false);
  }

  Future<List<PersonalHistoryEntry>> history({int limit = 100}) async {
    final userId = client.auth.currentUser?.id;
    if (userId == null) throw const AuthenticationException();
    final rows = await client
        .from('personal_decision_history')
        .select('id,recipe_id,plan_id,action,source,created_at,recipes(name,image_url,image_path)')
        .eq('user_id', userId)
        .order('created_at', ascending: false)
        .limit(limit.clamp(1, 500).toInt());
    final entries = rows.map((row) => Map<String, dynamic>.from(row)).toList(growable: false);
    for (final map in entries) {
      await _resolveNestedRecipeImage(map);
    }
    return entries.map(PersonalHistoryEntry.fromMap).toList(growable: false);
  }

  Future<List<ShoppingItem>> shoppingItems(String planId) async {
    final rows = await client
        .from('shopping_items')
        .select('id,name,quantity,unit,checked,checked_by,food_id,foods(category)')
        .eq('personal_today_plan_id', planId)
        .order('name');
    return rows.map((row) => ShoppingItem.fromMap(Map<String, dynamic>.from(row))).toList();
  }

  Future<void> setShoppingChecked(String itemId, bool checked) async {
    await client.from('shopping_items').update({
      'checked': checked,
      'checked_by': checked ? client.auth.currentUser?.id : null,
    }).eq('id', itemId);
  }

  Future<ShoppingItem> addShoppingItem({
    required String planId,
    required String name,
    num quantity = 1,
    String unit = '',
  }) async {
    final row = await client.from('shopping_items').insert({
      'personal_today_plan_id': planId,
      'name': name.trim(),
      'quantity': quantity,
      'unit': unit.trim(),
    }).select('id,name,quantity,unit,checked,checked_by,food_id').single();
    return ShoppingItem.fromMap(Map<String, dynamic>.from(row));
  }

  Future<ShoppingItem> updateShoppingItem({
    required String itemId,
    required String name,
    num quantity = 1,
    String unit = '',
  }) async {
    final row = await client.from('shopping_items').update({
      'name': name.trim(),
      'quantity': quantity,
      'unit': unit.trim(),
    }).eq('id', itemId).select('id,name,quantity,unit,checked,checked_by,food_id').single();
    return ShoppingItem.fromMap(Map<String, dynamic>.from(row));
  }

  Future<void> deleteShoppingItem(String itemId) async {
    await client.from('shopping_items').delete().eq('id', itemId);
  }

  Future<void> deleteShoppingItemsForPlans(Iterable<String> planIds) async {
    final ids = planIds.toSet().where((id) => id.trim().isNotEmpty).toList();
    if (ids.isEmpty) return;
    await client
        .from('shopping_items')
        .delete()
        .inFilter('personal_today_plan_id', ids);
  }


  Future<void> _resolveNestedRecipeImage(Map<String, dynamic> map) async {
    final recipe = map['recipes'];
    if (recipe is! Map) return;
    final nested = Map<String, dynamic>.from(recipe);
    final path = nested['image_path']?.toString().trim() ?? '';
    if (path.isEmpty) return;
    final signedUrl = await RecipeImageService(client: client).resolveSignedUrl(path);
    if (signedUrl != null && signedUrl.isNotEmpty) {
      nested['image_url'] = signedUrl;
    }
    map['recipes'] = nested;
  }

  Future<void> _syncPendingDecision() async {
    final pending = await offlineCache.readPendingTodayDecision();
    if (pending == null) return;
    final userId = client.auth.currentUser?.id;
    if (userId == null) return;

    final connectivity = await Connectivity().checkConnectivity();
    if (connectivity.contains(ConnectivityResult.none)) return;

    final type = pending['decision_type']?.toString();
    final value = pending['decision_value']?.toString();
    if (type == null || value == null || value.trim().isEmpty) {
      await offlineCache.clearPendingTodayDecision();
      return;
    }

    await client.rpc('set_personal_today_decision', params: {
      'p_decision_type': type,
      'p_decision_value': value,
    });
    await offlineCache.clearPendingTodayDecision();
  }

  String _dateOnly(DateTime value) =>
      '${value.year.toString().padLeft(4, '0')}-${value.month.toString().padLeft(2, '0')}-${value.day.toString().padLeft(2, '0')}';
}
