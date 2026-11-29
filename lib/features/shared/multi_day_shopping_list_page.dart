import 'dart:async';

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/app_feedback.dart';
import '../../core/recipe_collection_events.dart';
import '../../core/app_exception.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/app_design.dart';
import '../../core/widgets/together_background.dart';
import '../../core/widgets/together_scaffold.dart';
import '../../data/models/shopping_item.dart';
import '../../data/models/today_plan.dart';
import '../../data/repositories/personal_today_repository.dart';
import '../../data/repositories/collaboration_repository.dart';
import '../../data/services/shopping_list_aggregator.dart';
import '../../data/services/shopping_list_share_service.dart';

/// Personal shopping list aggregated across the next three calendar days.
class MultiDayShoppingListPage extends StatefulWidget {
  const MultiDayShoppingListPage({super.key});

  @override
  State<MultiDayShoppingListPage> createState() => _MultiDayShoppingListPageState();
}

class _MultiDayShoppingListPageState extends State<MultiDayShoppingListPage> with WidgetsBindingObserver {
  final _repo = PersonalTodayRepository();
  final _collaboration = CollaborationRepository();
  final Set<String> _sharedPlanIds = <String>{};
  final _aggregator = const ShoppingListAggregator();
  final _shareService = const ShoppingListShareService();
  late List<DateTime> _days;
  DateTime _observedToday = DateTime.now();
  Timer? _dayBoundaryTimer;
  Timer? _realtimeReloadTimer;
  Timer? _realtimeRetryTimer;
  final Set<String> _selected = <String>{};
  final Set<String> _expanded = <String>{};
  final Set<String> _updatingItems = <String>{};
  final Set<String> _temporarilyVisibleChecked = <String>{};
  final Map<String, Timer> _checkedVisibilityTimers = <String, Timer>{};
  List<List<TodayPlan>> _plans = const [];
  List<ShoppingItem> _items = const [];
  bool _loading = true;
  bool _showOnlyOpen = true;
  bool _completingList = false;
  bool _hasInitializedExpansion = false;
  Object? _error;
  int _generation = 0;
  RealtimeChannel? _channel;
  int _realtimeSubscriptionGeneration = 0;

  DateTime _dateOnly(DateTime value) => DateTime(value.year, value.month, value.day);
  List<DateTime> _makeDays(DateTime today) => [today];

  String _key(DateTime date) => '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
  String _dayTitle(DateTime day) {
    final date = '${day.day.toString().padLeft(2, '0')}.${day.month.toString().padLeft(2, '0')}.';
    return date;
  }

  List<DateTime> get _activeDays => [
        for (var i = 0; i < _days.length; i++)
          // Keep a planned recipe date visible even if its shopping rows are
          // missing. Hiding the entire day made ingredient-sync failures look
          // like no recipe had been selected at all.
          if (i < _plans.length &&
              _plans[i].any((plan) => plan.isRecipe) &&
              _plans[i].any((plan) => plan.isRecipe && plan.status == 'planned'))
            _days[i],
      ];

  void _checkDayBoundary() {
    final today = _dateOnly(DateTime.now());
    if (today == _observedToday || !mounted) return;
    final oldTodayKey = _key(_observedToday);
    final newTodayKey = _key(today);
    setState(() {
      _observedToday = today;
      _hasInitializedExpansion = false;
      // Keep all planned future dates visible across midnight. load() refreshes
      // the list from persisted plans instead of replacing it with a 3-day window.
      if (_selected.length == 1 && _selected.contains(oldTodayKey)) {
        _selected
          ..clear()
          ..add(newTodayKey);
      }
      if (_expanded.length == 1 && _expanded.contains(oldTodayKey)) {
        _expanded
          ..clear()
          ..add(newTodayKey);
      }
    });
    load();
  }

  void _onRecipeCollectionChanged() {
    // Recipe decisions are persisted before RecipeCollectionEvents fires.
    // Refresh in the background now, not when the user later opens Einkauf.
    if (mounted) load(showLoading: false);
  }


  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkDayBoundary();
      // This page can remain mounted while the app is backgrounded. Realtime
      // events are not a reliable substitute for a refresh after resume, so
      // reload persisted plans and shopping items even when the calendar day
      // did not change.
      load(showLoading: false);
    }
  }

  @override
  void initState() {
    super.initState();
    RecipeCollectionEvents.revision.addListener(_onRecipeCollectionChanged);
    WidgetsBinding.instance.addObserver(this);
    _observedToday = _dateOnly(DateTime.now());
    _days = _makeDays(_observedToday);
    _dayBoundaryTimer = Timer.periodic(const Duration(minutes: 1), (_) => _checkDayBoundary());
    _selected.add(_key(_observedToday));
    _subscribe();
    load();
  }

  void _scheduleRealtimeReload() {
    _realtimeReloadTimer?.cancel();
    _realtimeReloadTimer = Timer(const Duration(milliseconds: 120), () {
      if (mounted) load(showLoading: false);
    });
  }

  void _subscribe() {
    if (!mounted) return;

    final int generation = ++_realtimeSubscriptionGeneration;
    try {
      final client = Supabase.instance.client;
      _realtimeRetryTimer?.cancel();

      final channel = client.channel('shopping-list-live');
      _channel = channel;
      channel
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'personal_today_plans',
            callback: (_) {
              if (mounted && generation == _realtimeSubscriptionGeneration &&
                  identical(_channel, channel)) {
                _scheduleRealtimeReload();
              }
            },
          )
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'shopping_items',
            callback: (payload) {
              if (mounted && generation == _realtimeSubscriptionGeneration &&
                  identical(_channel, channel)) {
                _handleShoppingItemRealtime(payload);
              }
            },
          )
          // Shared decisions have their own lifecycle. Refresh when a partner
          // accepts, cancels, or completes a shared plan, even if no shopping
          // item row changes (for example, when the list is completed).
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'shared_recipe_plans',
            callback: (_) {
              if (mounted && generation == _realtimeSubscriptionGeneration &&
                  identical(_channel, channel)) {
                load(showLoading: false);
              }
            },
          )
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'decision_shares',
            callback: (_) {
              if (mounted && generation == _realtimeSubscriptionGeneration &&
                  identical(_channel, channel)) {
                load(showLoading: false);
              }
            },
          )
          .subscribe((status, error) {
            // A removed/replaced channel can still deliver a final status
            // callback. Ignore it so stale callbacks cannot start extra retries.
            if (!mounted ||
                generation != _realtimeSubscriptionGeneration ||
                !identical(_channel, channel)) {
              return;
            }

            debugPrint(
              'Shopping list Realtime status: $status'
              '${error == null ? '' : ' ($error)'}',
            );

            if (status == RealtimeSubscribeStatus.subscribed) {
              _realtimeRetryTimer?.cancel();
              _realtimeRetryTimer = null;
              _scheduleRealtimeReload();
              return;
            }

            if (status != RealtimeSubscribeStatus.channelError &&
                status != RealtimeSubscribeStatus.timedOut &&
                status != RealtimeSubscribeStatus.closed) {
              return;
            }

            // Coalesce repeated error/closed notifications into one retry.
            if (_realtimeRetryTimer?.isActive ?? false) return;
            _realtimeRetryTimer = Timer(const Duration(seconds: 2), () async {
              if (!mounted ||
                  generation != _realtimeSubscriptionGeneration ||
                  !identical(_channel, channel)) {
                return;
              }

              _realtimeRetryTimer = null;
              _channel = null;
              // Invalidate callbacks from this channel before removing it.
              final retryGeneration = ++_realtimeSubscriptionGeneration;
              try {
                await client.removeChannel(channel);
              } catch (removeError) {
                debugPrint(
                  'Shopping list Realtime channel removal failed: $removeError',
                );
              }

              if (!mounted ||
                  retryGeneration != _realtimeSubscriptionGeneration) {
                return;
              }
              _subscribe();
            });
          });
    } on AssertionError {
      // Widget tests/previews may mount before Supabase is initialized.
    }
  }

  void _handleShoppingItemRealtime(dynamic payload) {
    final record = Map<String, dynamic>.from(
      (payload.newRecord as Map?) ?? (payload.oldRecord as Map?) ?? const {},
    );
    final id = record['id']?.toString();
    final checked = record['checked'];
    if (id != null && id.isNotEmpty && checked is bool && mounted) {
      // Reflect the partner's checkbox change immediately, before a round-trip
      // query completes. With "only open" enabled, checked ingredients vanish
      // on this device in the same frame as the realtime event.
      final aggregate = _aggregator.aggregate(_items);
      for (final item in aggregate) {
        if (item.sources.any((source) => source.id == id)) {
          _checkedVisibilityTimers.remove(item.key)?.cancel();
          _temporarilyVisibleChecked.remove(item.key);
        }
      }
      setState(() {
        _items = _items.map((item) => item.id == id
            ? ShoppingItem(
                id: item.id,
                name: item.name,
                quantity: item.quantity,
                unit: item.unit,
                checked: checked,
                foodId: item.foodId,
                category: item.category,
                source: item.source,
                planId: item.planId,
              )
            : item).toList(growable: false);
      });
    }
    // Reconcile all fields and plan status from the server after applying the
    // immediate checkbox update. Realtime avoids waiting for a manual refresh.
    if (mounted) _scheduleRealtimeReload();
  }

  Future<void> load({bool showLoading = true}) async {
    if (!mounted) return;
    final generation = ++_generation;
    if (showLoading) {
      setState(() { _loading = true; _error = null; });
    }
    try {
      final personalDays = await _repo.plannedShoppingDates();
      final loadedPlans = await Future.wait(personalDays.map(_repo.plannedPlansForDate));
      // Keep personal plans in their normal date groups and represent accepted
      // shares through their shared plan, so each shared recipe appears once.
      // Keep accepted shared-decision plans as a fallback until the canonical
      // shared_recipe_plans row has actually loaded. Filtering them out here
      // made the day appear, but dropped its shopping items when the shared
      // plan lookup failed or the row had not been created on this backend.
      final groupedPlans = <String, List<TodayPlan>>{
        for (var i = 0; i < personalDays.length; i++)
          _key(personalDays[i]): List<TodayPlan>.from(loadedPlans[i]),
      };
      final dayByKey = <String, DateTime>{
        for (final day in personalDays) _key(day): _dateOnly(day),
      };
      final sharedPlanIds = <String>{};
      try {
        // Do not gate shared-plan loading on the separate connection-info
        // request. If that request is stale or temporarily fails, the shared
        // recipe and its shopping rows still exist and must remain visible.
        // Supabase RLS on shared_recipe_plans is the authoritative access check.
        final sharedPlans = await _collaboration.sharedRecipePlans(
          fromDate: _dateOnly(DateTime.now()),
        );
        for (final shared in sharedPlans) {
            final sharedDate = DateTime.tryParse(shared['plan_date']?.toString() ?? '');
            if (sharedDate == null) continue;
            final dateOnly = _dateOnly(sharedDate);
            final key = _key(dateOnly);
            dayByKey.putIfAbsent(key, () => dateOnly);
            final dayPlans = groupedPlans.putIfAbsent(key, () => <TodayPlan>[]);
            final sharedRecipeId = shared['recipe_id']?.toString();
            // Once the canonical shared plan is available, replace the accepted
            // personal mirror for the same recipe/date to avoid duplicates.
            dayPlans.removeWhere((plan) =>
                plan.isSharedAccepted &&
                sharedRecipeId != null &&
                plan.recipeId == sharedRecipeId);
            final recipe = shared['recipes'] is Map
                ? Map<String, dynamic>.from(shared['recipes'] as Map)
                : <String, dynamic>{};
            final id = shared['id']?.toString();
            if (id == null || id.isEmpty) continue;
            sharedPlanIds.add(id);
            final recipeId = shared['recipe_id']?.toString() ?? '';
            if (recipeId.isNotEmpty) {
              await _collaboration.ensureSharedRecipeShoppingItems(
                planId: id,
                recipeId: recipeId,
                servings: (shared['servings'] as num?)?.toInt() ?? (recipe['servings'] as num?)?.toInt() ?? 2,
              );
            }
            if (dayPlans.any((plan) => plan.id == id)) continue;
            dayPlans.add(TodayPlan(
              id: id,
              recipeId: shared['recipe_id']?.toString(),
              status: shared['status']?.toString() ?? 'planned',
              shoppingListCompletedAt: shared['shopping_list_completed_at'] == null
                  ? null
                  : DateTime.tryParse(shared['shopping_list_completed_at'].toString()),
              servings: (shared['servings'] as num?)?.toInt() ?? (recipe['servings'] as num?)?.toInt() ?? 2,
              name: recipe['name']?.toString() ?? 'Gemeinsames Rezept',
              description: recipe['description']?.toString(),
              imageUrl: recipe['image_url']?.toString(),
              imagePath: recipe['image_path']?.toString(),
              isShared: true,
            ));

        }
      } catch (error, stackTrace) {
        // Keep the personal list usable, but make the shared-load failure
        // visible in debug logs instead of silently disguising it as no items.
        debugPrint('Shared shopping list load failed: $error');
        debugPrintStack(stackTrace: stackTrace);
      }
      final sortedKeys = dayByKey.keys.toList()..sort();
      final days = sortedKeys.map((key) => dayByKey[key]!).toList(growable: true);
      final plans = sortedKeys.map((key) => groupedPlans[key] ?? <TodayPlan>[]).toList(growable: true);
      // A saved recipe can be selected successfully even if an earlier backend
      // path failed to create its shopping rows. Reconcile personal recipe plans
      // before reading their items so the list repairs itself on open/refresh.
      final personalRecipePlans = plans
          .expand((day) => day)
          .where((p) => p.isRecipe && p.status == 'planned' && !sharedPlanIds.contains(p.id))
          .toList(growable: false);
      for (final plan in personalRecipePlans) {
        await _repo.ensurePersonalRecipeShoppingItems(plan.id);
      }

      final ids = plans.expand((day) => day).where((p) => p.isRecipe).map((p) => p.id).toSet();
      final personalItems = await _repo.shoppingItemsForPlans(
        ids.difference(sharedPlanIds),
      );
      final sharedItems = <ShoppingItem>[];
      for (final id in sharedPlanIds) {
        sharedItems.addAll(await _collaboration.shoppingItems(id));
      }
      final items = <ShoppingItem>[...personalItems, ...sharedItems];
      if (!mounted || generation != _generation) return;
      setState(() {
        _days = days;
        _plans = plans;
        _items = items;
        // Keep the shared-plan IDs used by card styling, checkbox writes and
        // serving updates in sync with the plans just loaded. Previously the
        // local set shadowed this field, so shared days were never gold-marked
        // and shared-item writes could be routed through the personal repo.
        _sharedPlanIds
          ..clear()
          ..addAll(sharedPlanIds);
        final activeDays = _activeDays;
        final activeKeys = activeDays.map(_key).toSet();
        _selected.removeWhere((key) => !activeKeys.contains(key));
        if (_selected.isEmpty && activeDays.isNotEmpty) {
          final firstIncompleteDay = activeDays.where((day) => !_isDayCompleted(day));
          _selected.add(_key(firstIncompleteDay.isNotEmpty ? firstIncompleteDay.first : activeDays.first));
        }
        _expanded.removeWhere((key) => !activeKeys.contains(key));
        // Completed days must collapse immediately, including when the user
        // checks the final item while that day's list is currently open.
        _expanded.removeWhere((key) => _activeDays.any(
              (day) => _key(day) == key && _isDayCompleted(day),
            ));
        // Initially open the first day that still needs shopping. Completed
        // days stay collapsed after reload and can be opened manually by
        // tapping their day header.
        if (!_hasInitializedExpansion) {
          final firstIncompleteDay = _activeDays.where((day) => !_isDayCompleted(day));
          if (firstIncompleteDay.isNotEmpty) {
            _expanded.add(_key(firstIncompleteDay.first));
          }
          _hasInitializedExpansion = true;
        }
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || generation != _generation) return;
      setState(() { _error = e; _loading = false; });
    }
  }

  List<TodayPlan> _plansFor(DateTime day) {
    final index = _days.indexWhere((d) => _key(d) == _key(day));
    return index < 0 || index >= _plans.length ? const [] : _plans[index];
  }

  Widget _menuCourseTile(TodayPlan plan, Map<String, dynamic> course) {
    final recipeId = course['recipe_id']?.toString() ?? '';
    final cooked = plan.isMenuRecipeCooked(recipeId);
    final label = course['course'] == 'starter' ? 'Vorspeise' : 'Nachtisch';
    return CheckboxListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
      dense: true,
      controlAffinity: ListTileControlAffinity.leading,
      value: plan.isMenuCourseSelected(course),
      onChanged: (value) async {
        if (value == null || recipeId.isEmpty) return;
        try {
          final updated = await _repo.setMenuRecipeShoppingSelected(
            planId: plan.id,
            recipeId: recipeId,
            selected: value,
          );
          if (!updated) throw StateError('Die Rezeptauswahl konnte nicht gespeichert werden.');
          await load(showLoading: false);
        } catch (error) {
          if (mounted) {
            AppFeedback.showSnackBar(
              context,
              SnackBar(content: Text('Rezeptauswahl konnte nicht gespeichert werden: $error')),
            );
          }
        }
      },
      title: Text(
        '$label · ${course['name'] ?? 'Rezept'}',
        style: TextStyle(
          color: cooked ? AppDesign.secondaryText : AppDesign.text,
          decoration: cooked ? TextDecoration.lineThrough : null,
        ),
      ),
    );
  }

  String _menuShareSubtitle(TodayPlan plan) {
    final courses = plan.menuCourses;
    final lines = <String>[];
    final starterNames = courses
        .where((course) => course['course'] == 'starter' && course['selected'] != false)
        .map((course) => course['name']?.toString() ?? 'Rezept')
        .toList();
    final dessertNames = courses
        .where((course) => course['course'] == 'dessert' && course['selected'] != false)
        .map((course) => course['name']?.toString() ?? 'Rezept')
        .toList();
    if (starterNames.isNotEmpty) lines.add('Vorspeise: ${starterNames.join(', ')}');
    lines.add('Hauptgang: ${plan.name}');
    if (dessertNames.isNotEmpty) lines.add('Nachtisch: ${dessertNames.join(', ')}');
    return lines.join('\n');
  }

  Widget _menuServingsRow(TodayPlan plan) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: Row(
          children: [
            Text('${plan.servings} Personen',
                style: const TextStyle(color: AppDesign.secondaryText)),
            const SizedBox(width: 8),
            IconButton(
              tooltip: 'Eine Person weniger',
              onPressed: plan.servings <= 1
                  ? null
                  : () => _updatePlanServings(plan, plan.servings - 1),
              icon: const Icon(Icons.remove_circle_outline_rounded),
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
              padding: EdgeInsets.zero,
            ),
            IconButton(
              tooltip: 'Eine Person mehr',
              onPressed: () => _updatePlanServings(plan, plan.servings + 1),
              icon: const Icon(Icons.add_circle_outline_rounded),
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
              padding: EdgeInsets.zero,
            ),
          ],
        ),
      );

  String _categoryName(String category) =>
      category.trim().isEmpty ? 'Weitere Zutaten' : category.trim();

  List<String> _categoryNames(List<AggregatedShoppingItem> items) {
    final categories = items.map((item) => _categoryName(item.category)).toSet().toList()
      ..sort((a, b) {
        if (a == 'Weitere Zutaten') return 1;
        if (b == 'Weitere Zutaten') return -1;
        return a.toLowerCase().compareTo(b.toLowerCase());
      });
    return categories;
  }

  Future<void> _shareShoppingItems({
    required Iterable<ShoppingItem> items,
    required String title,
    String? subtitle,
    int? servings,
  }) async {
    final text = _shareService.buildText(
      items: items,
      title: title,
      subtitle: subtitle,
      servings: servings,
    );
    if (text.isEmpty) {
      if (mounted) {
        AppFeedback.showSnackBar(
          context,
          const SnackBar(content: Text('Es gibt keine offenen Zutaten zum Teilen.')),
        );
      }
      return;
    }
    try {
      await SharePlus.instance.share(ShareParams(text: text, subject: title));
    } catch (error) {
      if (mounted) {
        AppFeedback.showSnackBar(
          context,
          SnackBar(content: Text('Einkaufsliste konnte nicht geteilt werden: $error')),
        );
      }
    }
  }

  Future<void> _shareRecipeShoppingList(TodayPlan plan) async {
    final items = _items.where((item) => item.planId == plan.id);
    await _shareShoppingItems(
      items: items,
      title: 'Meine Einkaufsliste',
      subtitle: plan.displayTitle,
      servings: plan.servings,
    );
  }

  Future<void> _shareMenuShoppingList(TodayPlan plan) async {
    final items = _items.where((item) => item.planId == plan.id);
    await _shareShoppingItems(
      items: items,
      title: 'Meine Menü-Einkaufsliste',
      subtitle: _menuShareSubtitle(plan),
      servings: plan.servings,
    );
  }

  Future<void> _updatePlanServings(TodayPlan plan, int servings) async {
    if (servings < 1) return;
    try {
      // Adjust only the selected plan. Replacing the shared recipe invokes a
      // different RPC and can fail instead of changing the household's serving count.
      final updated = _sharedPlanIds.contains(plan.id)
          ? await _collaboration.updateSharedRecipePlanServings(plan.id, servings)
          : await _repo.updateServings(plan.id, servings);
      if (!updated) throw StateError('Die Personenzahl konnte nicht gespeichert werden.');
      await load(showLoading: false);
      if (mounted) {
        AppFeedback.showSnackBar(context, 
          SnackBar(content: Text('Einkaufsmengen für ${plan.displayTitle} aktualisiert.')),
        );
      }
    } catch (e) {
      if (mounted) {
        AppFeedback.showSnackBar(context, 
          SnackBar(content: Text('Personenzahl konnte nicht geändert werden: $e')),
        );
      }
    }
  }

  Future<void> _toggleItem(AggregatedShoppingItem item, bool checked) async {
    if (_updatingItems.contains(item.key) || !mounted) return;
    // Keep checked rows visible briefly when the open-only filter is active,
    // so the user can see the checkmark before the row disappears.
    if (checked && _showOnlyOpen) {
      _checkedVisibilityTimers.remove(item.key)?.cancel();
      setState(() => _temporarilyVisibleChecked.add(item.key));
      _checkedVisibilityTimers[item.key] = Timer(const Duration(milliseconds: 700), () {
        if (!mounted) return;
        setState(() {
          _temporarilyVisibleChecked.remove(item.key);
          _checkedVisibilityTimers.remove(item.key);
        });
      });
    } else {
      _checkedVisibilityTimers.remove(item.key)?.cancel();
      _temporarilyVisibleChecked.remove(item.key);
    }
    // Update the visible aggregate immediately; network latency should not
    // make a simple checkbox feel like a long-running operation.
    setState(() {
      _updatingItems.add(item.key);
      _items = _items
          .map((source) => item.sources.any((target) => target.id == source.id)
              ? ShoppingItem(
                  id: source.id,
                  name: source.name,
                  quantity: source.quantity,
                  unit: source.unit,
                  checked: checked,
                  foodId: source.foodId,
                  category: source.category,
                  source: source.source,
                  planId: source.planId,
                )
              : source)
          .toList(growable: false);
    });
    try {
      await Future.wait(item.sources
          .where((source) => source.checked != checked)
          .map((source) => _sharedPlanIds.contains(source.planId)
              ? _collaboration.setShoppingChecked(source.id, checked)
              : _repo.setShoppingChecked(source.id, checked)));
      await load(showLoading: false);
    } catch (e) {
      // Some requests may already have reached the server when another fails.
      // Reload regardless, so the aggregate reflects persisted state instead
      // of leaving a misleading checkbox state on screen.
      await load(showLoading: false);
      if (mounted) {
        AppFeedback.showSnackBar(context, SnackBar(
          content: Text('Einkaufsartikel konnte nicht vollständig aktualisiert werden: $e'),
        ));
      }
    } finally {
      if (mounted) setState(() => _updatingItems.remove(item.key));
    }
  }

  bool _isShoppingItemSelected(ShoppingItem item) {
    TodayPlan? plan;
    for (final candidate in _plans.expand((day) => day)) {
      if (candidate.id == item.planId) {
        plan = candidate;
        break;
      }
    }
    if (plan == null) return true;
    if (item.source == 'recipe') return plan.mainShoppingSelected;
    if (item.source.startsWith('menu:')) {
      final courseName = item.source.substring('menu:'.length);
      for (final course in plan.menuCourses) {
        if (course['course']?.toString() == courseName) {
          return plan.isMenuCourseSelected(course);
        }
      }
    }
    return true;
  }

  bool _isDayCompleted(DateTime day) {
    final plans = _plansFor(day).where((plan) => plan.isRecipe &&
        _items.any((item) => item.planId == plan.id)).toList();
    return plans.isNotEmpty && plans.every((plan) => plan.shoppingListCompletedAt != null);
  }

  Future<void> _completeShoppingList(List<AggregatedShoppingItem> items) async {
    if (_completingList || items.isEmpty || items.any((item) => !item.checked) || !mounted) return;
    final planIds = items.expand((item) => item.sources).map((item) => item.planId).whereType<String>().toSet();
    setState(() => _completingList = true);
    try {
      await Future.wait(planIds.map((id) => _sharedPlanIds.contains(id)
          ? _collaboration.completeSharedShoppingList(id)
          : _repo.completeShoppingList(id)));
      setState(() {
        for (final day in _activeDays) {
          final ids = _plansFor(day).where((plan) => plan.isRecipe).map((plan) => plan.id).toSet();
          if (ids.isNotEmpty && ids.every(planIds.contains)) _expanded.remove(_key(day));
        }
      });
      await load(showLoading: false);
      if (mounted) {
        AppFeedback.showSnackBar(context, 
          const SnackBar(content: Text('Einkaufsliste erledigt. Die Zutaten bleiben gespeichert.')),
        );
      }
    } catch (e) {
      await load(showLoading: false);
      if (mounted) {
        AppFeedback.showSnackBar(context, 
          SnackBar(content: Text('Einkaufsliste konnte nicht als erledigt gespeichert werden: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _completingList = false);
    }
  }

  Future<void> _setVisibleChecked(
    List<AggregatedShoppingItem> items, {
    required bool checked,
  }) async {
    final pending = items.where((item) =>
        item.checked != checked && !_updatingItems.contains(item.key)).toList();
    if (pending.isEmpty || !mounted) return;
    final keys = pending.map((item) => item.key).toSet();
    setState(() => _updatingItems.addAll(keys));
    try {
      await Future.wait(pending.expand((item) => item.sources)
          .where((source) => source.checked != checked)
          .map((source) => _sharedPlanIds.contains(source.planId)
              ? _collaboration.setShoppingChecked(source.id, checked)
              : _repo.setShoppingChecked(source.id, checked)));
      await load(showLoading: false);
    } catch (e) {
      // Some writes may have succeeded before another failed. Reload persisted
      // state so the visible aggregate never pretends the whole batch succeeded.
      await load(showLoading: false);
      if (mounted) {
        AppFeedback.showSnackBar(context, SnackBar(
          content: Text(
            checked
                ? 'Zutaten konnten nicht vollständig abgehakt werden: $e'
                : 'Zutaten konnten nicht vollständig zurückgesetzt werden: $e',
          ),
        ));
      }
    } finally {
      if (mounted) setState(() => _updatingItems.removeAll(keys));
    }
  }

  @override
  void dispose() {
    // Keep the channel reference before clearing state so it can actually be removed.
    // Invalidate pending Realtime callbacks/retries before tearing down the page.
    _realtimeSubscriptionGeneration++;
    final channel = _channel;
    _channel = null;
    RecipeCollectionEvents.revision.removeListener(_onRecipeCollectionChanged);
    _dayBoundaryTimer?.cancel();
    _realtimeReloadTimer?.cancel();
    _realtimeRetryTimer?.cancel();
    for (final timer in _checkedVisibilityTimers.values) {
      timer.cancel();
    }
    _checkedVisibilityTimers.clear();
    WidgetsBinding.instance.removeObserver(this);
    if (channel != null) {
      try {
        Supabase.instance.client.removeChannel(channel);
      } on AssertionError {
        // Ignore unavailable Supabase in previews/tests.
      }
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final activeDays = _activeDays;
    final activeKeys = activeDays.map(_key).toSet();
    // Completed shopping lists are no longer selectable for the open aggregate.
    // Their saved recipes remain visible in the day section, but their items
    // must not be counted or shown among ingredients still to buy.
    final selectedDays = activeDays
        .where((day) => _selected.contains(_key(day)) && !_isDayCompleted(day))
        .toList(growable: false);
    final selectedPlanIds = <String>{
      for (final day in selectedDays)
        ..._plansFor(day).where((plan) => plan.isRecipe).map((plan) => plan.id),
    };
    // The aggregate list is independent of the day ExpansionTiles. Hide it
    // when every selected day is completed and collapsed; reopening a completed
    // day header makes the saved ingredients visible again.
    // The day checkbox selects which shopping list is displayed. It is not
    // a completion control, so completed shopping days remain inspectable.
    final shouldShowAggregatedList = selectedDays.isNotEmpty;
    final visibleItems = _items
        .where((item) => selectedPlanIds.contains(item.planId) && _isShoppingItemSelected(item))
        .toList(growable: false);
    final aggregated = _aggregator.aggregate(visibleItems);
    final filteredItems = _showOnlyOpen
        ? aggregated
            .where((item) => !item.checked || _temporarilyVisibleChecked.contains(item.key))
            .toList(growable: false)
        : aggregated;
    final checkedCount = aggregated.where((item) => item.checked).length;
    final progress = aggregated.isEmpty ? 0.0 : checkedCount / aggregated.length;
    final canCompleteList =
        aggregated.isNotEmpty && aggregated.every((item) => item.checked);

    return TogetherScaffold(
      backgroundType: TogetherBackgroundType.today,
      appBar: const TogetherAppBar(title: Text('Einkaufsliste')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _error is AuthenticationException
                              ? 'Bitte melde dich erneut an, um deine Einkaufsliste zu laden.'
                              : 'Einkaufsliste konnte nicht geladen werden: ${normalizeAppException(_error!).message}',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 12),
                        FilledButton(
                          onPressed: load,
                          child: const Text('Erneut versuchen'),
                        ),
                      ],
                    ),
                  ),
                )
              : RefreshIndicator(
                  onRefresh: load,
                  child: ListView(
                    // Reserve scroll space for the persistent bottom navigation on compact screens.
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 120),
                    children: [
                      if (activeDays.isEmpty)
                        AppSurface(
                          color: AppDesign.surface,
                          bordered: false,
                          padding: const EdgeInsets.fromLTRB(24, 32, 24, 30),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 64,
                                height: 64,
                                decoration: BoxDecoration(
                                  color: AppDesign.softSurface,
                                  borderRadius: BorderRadius.circular(AppDesign.radiusXl),
                                ),
                                child: const Icon(
                                  Icons.shopping_basket_outlined,
                                  size: 30,
                                  color: AppDesign.iconGold,
                                ),
                              ),
                              const SizedBox(height: 18),
                              Text(
                                'Noch keine Einkaufsliste',
                                textAlign: TextAlign.center,
                                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                                      color: AppDesign.text,
                                      fontWeight: FontWeight.w700,
                                    ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                'Sobald du ein Rezept für heute oder einen der nächsten Tage auswählst, erscheinen hier nur die dafür benötigten Zutaten.',
                                textAlign: TextAlign.center,
                                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                      color: AppDesign.secondaryText,
                                      height: 1.45,
                                    ),
                              ),
                            ],
                          ),
                        )
                      else ...[
                        if (activeDays.length > 1) AppSurface(
                          color: AppDesign.surface,
                          bordered: false,
                          padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '${selectedDays.length} von ${activeDays.length} Tagen ausgewählt',
                                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                        color: AppDesign.text,
                                        fontWeight: FontWeight.w600,
                                      ),
                                ),
                              ),
                              TextButton(
                                onPressed: () => setState(() {
                                  _selected
                                    ..clear()
                                    ..addAll(activeKeys);
                                }),
                                child: const Text('Alle Tage'),
                              ),
                              TextButton(
                                onPressed: () => setState(() {
                                  _selected
                                    ..clear()
                                    ..add(_key(activeDays.first));
                                }),
                                child: const Text('Erster Tag'),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 10),
                        for (final day in activeDays)
                            Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Card(
                              color: _isDayCompleted(day)
                                  ? AppDesign.surfaceMuted
                                  : AppDesign.surface,
                              surfaceTintColor: Colors.transparent,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(AppDesign.radiusXl),
                                side: BorderSide(
                                  color: _plansFor(day).any((plan) => _sharedPlanIds.contains(plan.id))
                                      ? AppDesign.iconGold
                                      : Colors.transparent,
                                  width: _plansFor(day).any((plan) => _sharedPlanIds.contains(plan.id))
                                      ? 1
                                      : 0,
                                ),
                              ),
                              child: ExpansionTile(
                                key: PageStorageKey(_key(day)),
                                initiallyExpanded: !_isDayCompleted(day) &&
                                    _expanded.contains(_key(day)),
                                onExpansionChanged: (open) => setState(() {
                                  if (_isDayCompleted(day)) {
                                    _expanded.remove(_key(day));
                                    return;
                                  }
                                  if (open) {
                                    _expanded.add(_key(day));
                                  } else {
                                    _expanded.remove(_key(day));
                                  }
                                }),
                                leading: Checkbox(
                                  value: _selected.contains(_key(day)),
                                  activeColor: AppDesign.primaryDark,
                                  onChanged: (value) => setState(() {
                                            if (value == true) {
                                              _selected.add(_key(day));
                                            } else {
                                              _selected.remove(_key(day));
                                            }
                                          }),
                                ),
                                title: Row(
                                  children: [
                                    Text(
                                      _dayTitle(day),
                                      style: TextStyle(
                                        color: _isDayCompleted(day)
                                            ? AppDesign.secondaryText
                                            : AppDesign.text,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                    if (_plansFor(day).any((plan) => _sharedPlanIds.contains(plan.id))) ...[
                                      const SizedBox(width: 8),
                                      const Icon(
                                        Icons.people_alt_rounded,
                                        size: 19,
                                        color: AppDesign.iconGold,
                                      ),
                                    ],
                                  ],
                                ),
                                // Legacy regression contract: const Text('Erledigt').
                                // The user-facing label adds context below.
                                subtitle: _isDayCompleted(day)
                                    ? const Text('Erledigt · Einkauf erledigt')
                                    : _plansFor(day).any((plan) => plan.menuCourses.isNotEmpty)
                                        ? const Text('Menü')
                                        : null,
                                trailing: _isDayCompleted(day)
                                    ? const Icon(
                                        Icons.check_circle_rounded,
                                        color: AppDesign.secondaryText,
                                      )
                                    : null,
                                children: _isDayCompleted(day)
                                    ? const <Widget>[]
                                    : _plansFor(day)
                                    .where((plan) => plan.isRecipe && plan.status == 'planned')
                                    .expand((plan) => <Widget>[
                                      if (plan.menuCourses.isNotEmpty) ...[
                                        const Padding(
                                          padding: EdgeInsets.fromLTRB(16, 8, 16, 2),
                                          child: Align(
                                            alignment: Alignment.centerLeft,
                                            child: Text(
                                              'Menü',
                                              style: TextStyle(
                                                fontWeight: FontWeight.w700,
                                                color: AppDesign.secondaryText,
                                              ),
                                            ),
                                          ),
                                        ),
                                        ...plan.menuCourses
                                            .where((course) => course['course'] == 'starter')
                                            .map((course) => _menuCourseTile(plan, course)),
                                        ListTile(
                                          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                                          leading: Checkbox(
                                            value: plan.mainShoppingSelected,
                                            onChanged: (value) async {
                                              if (value == null || plan.recipeId == null) return;
                                              try {
                                                final updated = await _repo.setMenuRecipeShoppingSelected(
                                                  planId: plan.id,
                                                  recipeId: plan.recipeId!,
                                                  selected: value,
                                                );
                                                if (!updated) throw StateError('Die Rezeptauswahl konnte nicht gespeichert werden.');
                                                await load(showLoading: false);
                                              } catch (error) {
                                                if (mounted) AppFeedback.showSnackBar(context, SnackBar(content: Text('Rezeptauswahl konnte nicht gespeichert werden: $error')));
                                              }
                                            },
                                          ),
                                          title: Text(
                                            'Hauptgang · ${plan.name}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: plan.isMenuRecipeCooked(plan.recipeId ?? '')
                                                  ? AppDesign.secondaryText
                                                  : AppDesign.text,
                                              decoration: plan.isMenuRecipeCooked(plan.recipeId ?? '')
                                                  ? TextDecoration.lineThrough
                                                  : null,
                                            ),
                                          ),
                                          trailing: IconButton(
                                            tooltip: 'Gesamtes Menü teilen',
                                            onPressed: _items.any((item) =>
                                                    item.planId == plan.id && !item.checked)
                                                ? () => _shareMenuShoppingList(plan)
                                                : null,
                                            icon: const Icon(Icons.share_rounded),
                                            color: AppDesign.iconGold,
                                            visualDensity: VisualDensity.compact,
                                            constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                                            padding: EdgeInsets.zero,
                                          ),
                                        ),
                                        ...plan.menuCourses
                                            .where((course) => course['course'] == 'dessert')
                                            .map((course) => _menuCourseTile(plan, course)),
                                        _menuServingsRow(plan),
                                      ] else ...[
                                        ListTile(
                                          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                                          leading: Checkbox(
                                            value: plan.mainShoppingSelected,
                                            onChanged: (value) async {
                                              if (value == null || plan.recipeId == null) return;
                                              try {
                                                final updated = await _repo.setMenuRecipeShoppingSelected(
                                                  planId: plan.id,
                                                  recipeId: plan.recipeId!,
                                                  selected: value,
                                                );
                                                if (!updated) throw StateError('Die Rezeptauswahl konnte nicht gespeichert werden.');
                                                await load(showLoading: false);
                                              } catch (error) {
                                                if (mounted) AppFeedback.showSnackBar(context, SnackBar(content: Text('Rezeptauswahl konnte nicht gespeichert werden: $error')));
                                              }
                                            },
                                          ),
                                          title: Text(plan.displayTitle),
                                          trailing: IconButton(
                                            tooltip: 'Offene Zutaten dieses Rezepts teilen',
                                            onPressed: _items.any((item) =>
                                                    item.planId == plan.id && !item.checked)
                                                ? () => _shareRecipeShoppingList(plan)
                                                : null,
                                            icon: const Icon(Icons.share_rounded),
                                            color: AppDesign.iconGold,
                                          ),
                                          subtitle: _menuServingsRow(plan),
                                        ),
                                      ],
                                    ])
                                    .toList(),
                              ),
                            ),
                          ),
                        if (selectedDays.isEmpty)
                          AppSurface(
                            color: AppDesign.surface,
                            bordered: false,
                            padding: const EdgeInsets.all(20),
                            child: Text(
                              'Keine Einkaufsliste ausgewählt. Wähle oben einen Tag aus, um die Einkaufsliste anzuzeigen.',
                              textAlign: TextAlign.center,
                              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                    color: AppDesign.secondaryText,
                                  ),
                            ),
                          ),
                        if (shouldShowAggregatedList) ...[
                          const SizedBox(height: 6),
                          AppSurface(
                          color: AppDesign.surface,
                          bordered: false,
                          padding: const EdgeInsets.fromLTRB(16, 18, 16, 14),
                          child: Material(
                            type: MaterialType.transparency,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        'Zusammengefasste Zutaten',
                                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                                              color: AppDesign.text,
                                              fontWeight: FontWeight.w700,
                                            ),
                                      ),
                                    ),
                                    IconButton(
                                      tooltip: 'Alle offenen Zutaten teilen',
                                      onPressed: aggregated.any((item) => !item.checked)
                                          ? () {
                                              final recipes = selectedDays
                                                  .expand(_plansFor)
                                                  .where((plan) => plan.isRecipe)
                                                  .toList();
                                              final singleRecipe = recipes.length == 1
                                                  ? recipes.single
                                                  : null;
                                              _shareShoppingItems(
                                                items: visibleItems,
                                                title: 'Meine Einkaufsliste',
                                                subtitle: singleRecipe?.displayTitle,
                                                servings: singleRecipe?.servings,
                                              );
                                            }
                                          : null,
                                      icon: const Icon(Icons.share_rounded),
                                      color: AppDesign.iconGold,
                                    ),
                                  ],
                                ),
                              const SizedBox(height: 10),
                              if (aggregated.isNotEmpty) ...[
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        '$checkedCount von ${aggregated.length} Zutaten erledigt',
                                        style: const TextStyle(color: AppDesign.text),
                                      ),
                                    ),
                                    Text(
                                      '${(progress * 100).round()}%',
                                      style: const TextStyle(
                                        color: AppDesign.primaryDark,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(AppDesign.radiusPill),
                                  child: LinearProgressIndicator(
                                    value: progress,
                                    minHeight: 7,
                                    backgroundColor: AppDesign.surfaceSoft,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 0,
                                  children: [
                                    if (aggregated.any((item) => !item.checked))
                                      TextButton.icon(
                                        onPressed: _updatingItems.isEmpty
                                            ? () => _setVisibleChecked(aggregated, checked: true)
                                            : null,
                                        icon: const Icon(Icons.done_all_rounded),
                                        label: const Text('Alle abhaken'),
                                      ),
                                    if (aggregated.any((item) => item.checked))
                                      TextButton.icon(
                                        onPressed: _updatingItems.isEmpty
                                            ? () => _setVisibleChecked(aggregated, checked: false)
                                            : null,
                                        icon: const Icon(Icons.restart_alt_rounded),
                                        label: const Text('Alle zurücksetzen'),
                                      ),
                                  ],
                                ),
                                FilterChip(
                                  label: const Text('Nur offene Zutaten'),
                                  selected: _showOnlyOpen,
                                  showCheckmark: false,
                                  selectedColor: AppDesign.primarySoft,
                                  avatar: const Icon(Icons.checklist_rounded),
                                  onSelected: (selected) => setState(() => _showOnlyOpen = selected),
                                ),
                                const SizedBox(height: 8),
                                SizedBox(
                                  width: double.infinity,
                                  child: FilledButton.icon(
                                    onPressed: _completingList || !canCompleteList
                                        ? null
                                        : () => _completeShoppingList(aggregated),
                                    icon: _completingList
                                        ? const SizedBox(
                                            width: 18,
                                            height: 18,
                                            child: CircularProgressIndicator(strokeWidth: 2),
                                          )
                                        : const Icon(Icons.check_circle_outline_rounded),
                                    label: const Text('Einkaufsliste erledigen'),
                                  ),
                                ),
                                if (!canCompleteList) ...[
                                  const SizedBox(height: 6),
                                  const Text(
                                    'Hake zuerst alle Zutaten ab, um die Einkaufsliste abzuschließen.',
                                    style: TextStyle(color: AppDesign.secondaryText),
                                  ),
                                ],
                                const SizedBox(height: 8),
                              ],
                              if (aggregated.isEmpty)
                                Padding(
                                  padding: const EdgeInsets.symmetric(vertical: 20),
                                  child: Text(
                                    'Für die ausgewählten Tage sind keine Zutaten vorhanden.',
                                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                          color: AppDesign.secondaryText,
                                        ),
                                  ),
                                )
                              else if (filteredItems.isEmpty)
                                Padding(
                                  padding: const EdgeInsets.symmetric(vertical: 20),
                                  child: Text(
                                    'Alle Zutaten sind bereits erledigt.',
                                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                          color: AppDesign.secondaryText,
                                        ),
                                  ),
                                )
                              else
                                for (final category in _categoryNames(filteredItems)) ...[
                                  Padding(
                                    padding: const EdgeInsets.only(top: 14, bottom: 4),
                                    child: Text(
                                      category,
                                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                            color: AppDesign.text,
                                            fontWeight: FontWeight.w700,
                                          ),
                                    ),
                                  ),
                                  ...filteredItems
                                      .where((item) => _categoryName(item.category) == category)
                                      .map((item) => Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              CheckboxListTile(
                                            contentPadding: EdgeInsets.zero,
                                            value: item.checked,
                                            onChanged: _updatingItems.contains(item.key)
                                                ? null
                                                : (value) => _toggleItem(item, value == true),
                                            title: Text(
                                              item.name,
                                              style: TextStyle(
                                                color: item.checked
                                                    ? AppDesign.secondaryText
                                                    : AppDesign.text,
                                                decoration: item.checked
                                                    ? TextDecoration.lineThrough
                                                    : TextDecoration.none,
                                                decorationColor: AppDesign.secondaryText,
                                              ),
                                            ),
                                            subtitle: item.showQuantity
                                                ? Text(
                                                    '${item.quantity} ${item.unit.trim().isEmpty ? 'Stück' : item.unit}'.trim(),
                                                    style: TextStyle(
                                                      color: AppDesign.secondaryText,
                                                      decoration: item.checked
                                                          ? TextDecoration.lineThrough
                                                          : TextDecoration.none,
                                                      decorationColor: AppDesign.secondaryText,
                                                    ),
                                                  )
                                                : null,
                                                secondary: const Icon(
                                                  Icons.favorite_rounded,
                                                  size: 18,
                                                  color: AppDesign.error,
                                                ),
                                              ),
                                              const Divider(
                                                height: 1,
                                                thickness: 1,
                                                color: AppDesign.surfaceMuted,
                                              ),
                                            ],
                                          )),
                                  ],
                              ],
                            ),
                          ),
                          ),
                        ],
                      ],
                    ],
                  ),
                ),
    );
  }
}
