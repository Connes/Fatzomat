import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/app_feedback.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/widgets/together_scaffold.dart';
import '../../core/widgets/together_background.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/async_error.dart';
import '../../core/error_text.dart';
import '../../core/app_design.dart';
import '../../core/german_alphabetical_sort.dart';
import '../../core/recipe_collection_events.dart';
import '../../data/models/shopping_item.dart';
import '../../data/models/today_plan.dart';
import '../../data/services/shopping_list_aggregator.dart';
import '../../data/repositories/collaboration_repository.dart';
import 'controllers/today_controller.dart';
import '../recipes/recipe_detail_page.dart';
import 'menu_builder_page.dart';
import '../../core/food_mode.dart';
import '../../core/services/food_choice_asset_service.dart';
import '../food_modes/food_mode_page.dart';
import 'restaurant_details_dialog.dart';
import '../food_modes/delivery_services_page.dart';
import 'surprise_mode_roulette_page.dart';
import 'connection_page.dart';
import '../../data/repositories/recipe_repository.dart';
import '../../data/repositories/personal_today_repository.dart';
import '../../data/repositories/restaurant_favorites_repository.dart';
import '../../data/models/decision_share.dart';

class TodayPage extends StatefulWidget {
  final DateTime? initialDate;
  final ValueChanged<int>? onNavigateToTab;
  final VoidCallback? onNavigateToToday;
  final ValueListenable<int>? resetToTodaySignal;
  final ValueListenable<DateTime?>? notificationDateSignal;

  const TodayPage({
    super.key,
    this.initialDate,
    this.onNavigateToTab,
    this.onNavigateToToday,
    this.resetToTodaySignal,
    this.notificationDateSignal,
  });

  @override
  State<TodayPage> createState() => _TodayPageState();
}

class _TodayPageState extends State<TodayPage> with WidgetsBindingObserver {
  final repo = PersonalTodayRepository();
  final recipeRepo = RecipeRepository();
  late final TodayController controller;
  TodayPlan? plan;
  late DateTime _selectedDate;
  late DateTime _displayedDate;
  int _pageTransitionDirection = 1;
  double _dragOffset = 0;
  DateTime _lastObservedDay = DateTime.now();
  Timer? _dayBoundaryTimer;
  bool loading = true;
  int _loadGeneration = 0;
  Object? loadError;
  RealtimeChannel? channel;
  CollaborationRepository? _collaboration;
  bool _loadingDecisionMessage = false;
  DecisionShare? _pendingDecisionShare;
  String? _partnerDisplayName;
  bool _decisionShareActionInFlight = false;

  bool get _isSelectedDateToday {
    final now = DateTime.now();
    return _selectedDate.year == now.year && _selectedDate.month == now.month && _selectedDate.day == now.day;
  }

  CollaborationRepository get _collaborationRepository =>
      _collaboration ??= CollaborationRepository();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.resetToTodaySignal?.addListener(_resetToToday);
    widget.notificationDateSignal?.addListener(_handleNotificationDateChanged);
    final today = _dateOnly(DateTime.now());
    _selectedDate = _dateOnly(widget.initialDate ?? today);
    if (_selectedDate.isBefore(today)) _selectedDate = today;
    _displayedDate = _selectedDate;
    _lastObservedDay = today;
    _dayBoundaryTimer = Timer.periodic(const Duration(minutes: 1), (_) => _checkDayBoundary());
    controller = TodayController();
    load();
    RecipeCollectionEvents.revision.addListener(_onRecipeCollectionChanged);
    _subscribeRealtime();
  }

  DateTime _dateOnly(DateTime date) => DateTime(date.year, date.month, date.day);

  void _handleNotificationDateChanged() {
    final requestedDate = widget.notificationDateSignal?.value;
    if (requestedDate == null || !mounted) return;
    final today = _dateOnly(DateTime.now());
    final target = _dateOnly(requestedDate);
    final targetDate = target.isBefore(today) ? today : target;
    final direction = targetDate.isBefore(_selectedDate) ? -1 : 1;
    setState(() {
      _selectedDate = targetDate;
      _displayedDate = targetDate;
      _pageTransitionDirection = direction;
      loading = true;
      loadError = null;
    });
    load();
  }

  void _resetToToday() {
    if (!mounted) return;
    final today = _dateOnly(DateTime.now());
    final direction = today.isBefore(_selectedDate) ? -1 : 1;
    setState(() {
      _selectedDate = today;
      _pageTransitionDirection = direction;
      loading = true;
      loadError = null;
    });
    load();
  }

  @override
  void didUpdateWidget(covariant TodayPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.resetToTodaySignal != widget.resetToTodaySignal) {
      oldWidget.resetToTodaySignal?.removeListener(_resetToToday);
      widget.resetToTodaySignal?.addListener(_resetToToday);
    }
    if (oldWidget.notificationDateSignal != widget.notificationDateSignal) {
      oldWidget.notificationDateSignal?.removeListener(_handleNotificationDateChanged);
      widget.notificationDateSignal?.addListener(_handleNotificationDateChanged);
    }
  }

  void _shiftSelectedDate(int days) {
    final today = _dateOnly(DateTime.now());
    // Move by calendar date, not by 24 elapsed hours. A local day can be 23 or 25 hours
    // across daylight-saving transitions, which would otherwise keep the date unchanged.
    final target = DateTime(
      _selectedDate.year,
      _selectedDate.month,
      _selectedDate.day + days,
    );
    if (target.isBefore(today)) return;
    setState(() {
      _selectedDate = target;
      _pageTransitionDirection = days.sign;
      // Hide the previous day's plan while the target date loads. Otherwise
      // a removal tap can accidentally act on the stale plan ID.
      loading = true;
      loadError = null;
    });
    load();
  }

  Future<void> _jumpToOpenDecision({required bool forward}) async {
    if (loading) return;
    try {
      final target = await repo.nextOpenDecisionDate(
        fromDate: _selectedDate,
        forward: forward,
      );
      if (!mounted) return;
      if (target == null) {
        AppFeedback.showSnackBar(context, 
          const SnackBar(content: Text('Keine weitere offene Entscheidung gefunden.')),
        );
        return;
      }
      setState(() {
        _selectedDate = _dateOnly(target);
        _pageTransitionDirection = forward ? 1 : -1;
        loading = true;
        loadError = null;
      });
      await load();
    } catch (error) {
      if (!mounted) return;
      AppFeedback.showSnackBar(context, 
        SnackBar(content: Text(friendlyError(error))),
      );
    }
  }

  void _checkDayBoundary() {
    final nowDay = _dateOnly(DateTime.now());
    if (nowDay == _lastObservedDay) return;
    final previousDay = _lastObservedDay;
    _lastObservedDay = nowDay;
    // Follow the calendar only when the user was viewing the previous Today.
    // A future/past date they deliberately selected stays selected.
    if (_dateOnly(_selectedDate) == previousDay && mounted) {
      setState(() {
        _selectedDate = nowDay;
        _pageTransitionDirection = 1;
      });
      load();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _checkDayBoundary();
  }

  void _onRecipeCollectionChanged() {
    if (mounted) load();
  }

  void _subscribeRealtime() {
    try {
      final client = Supabase.instance.client;
      channel = client.channel('today-plan');
      channel!
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'personal_today_plans',
          callback: (_) {
            if (mounted) load();
          },
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'decision_shares',
          callback: (payload) {
            if (!mounted) return;
            // Acceptance updates the share row. Reload immediately so the sender's
            // Today card reflects the shared decision without requiring a tap.
            final newRecord = payload.newRecord;
            final oldRecord = payload.oldRecord;
            final acceptedAt = newRecord['accepted_at'];
            final oldAcceptedAt = oldRecord['accepted_at'];
            final deliveredAt = newRecord['push_delivered_at'];
            final oldDeliveredAt = oldRecord['push_delivered_at'];
            if (acceptedAt != oldAcceptedAt ||
                deliveredAt != oldDeliveredAt ||
                payload.eventType == PostgresChangeEvent.insert ||
                payload.eventType == PostgresChangeEvent.delete) {
              load();
            }
          },
        )
        .subscribe();
    } on AssertionError {
      // Widget tests and offline previews can mount before Supabase exists.
    }
  }

  Future<void> load() async {
    final generation = ++_loadGeneration;
    final requestedDate = DateTime(_selectedDate.year, _selectedDate.month, _selectedDate.day);
    try {
      final selectedPlan = await repo.todayPlan(date: requestedDate);
      DecisionShare? pendingShare;
      try {
        pendingShare = await _collaborationRepository.pendingDecisionShareForDate(requestedDate);
        final connection = await _collaborationRepository.connectionInfo();
        _partnerDisplayName = connection?.partnerDisplayName?.trim();
      } catch (_) {
        // Shared decisions are additive UI and must not block the day view.
      }
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _displayedDate = requestedDate;
        plan = selectedPlan;
        loading = false;
        loadError = null;
        _pendingDecisionShare = pendingShare;
      });
    } catch (error) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        loading = false;
        loadError = error;
      });
    }
  }

  Future<void> _acceptPendingDecisionShare() async {
    final share = _pendingDecisionShare;
    if (share == null || _decisionShareActionInFlight) return;
    setState(() => _decisionShareActionInFlight = true);
    try {
      await _collaborationRepository.acceptDecisionShare(share.id);
      if (!mounted) return;
      AppFeedback.showSnackBar(context, 
        const SnackBar(content: Text('Geteilte Entscheidung übernommen.')),
      );
      await load();
    } catch (error) {
      if (!mounted) return;
      AppFeedback.showSnackBar(context, 
        SnackBar(content: Text(friendlyError(error))),
      );
    } finally {
      if (mounted) setState(() => _decisionShareActionInFlight = false);
    }
  }

  Future<void> _rejectPendingDecisionShare() async {
    final share = _pendingDecisionShare;
    if (share == null || _decisionShareActionInFlight) return;
    setState(() => _decisionShareActionInFlight = true);
    try {
      await _collaborationRepository.rejectDecisionShare(share.id);
      if (!mounted) return;
      await load();
    } catch (error) {
      if (!mounted) return;
      AppFeedback.showSnackBar(context, 
        SnackBar(content: Text(friendlyError(error))),
      );
    } finally {
      if (mounted) setState(() => _decisionShareActionInFlight = false);
    }
  }

  Future<void> _openMenuBuilder() async {
    final current = plan;
    if (current == null || !current.isRecipe) return;
    final saved = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => MenuBuilderPage(plan: current, planDate: _selectedDate)),
    );
    if (saved == true && mounted) await load();
  }

  Future<void> _editTodayDecision() async {
    final current = plan;
    if (current == null) return;

    switch (current.decisionType) {
      case 'order':
        await _openMode(FoodMode.order, replaceExistingDecision: true);
        break;
      case 'dine_out':
        await _openMode(FoodMode.dineOut, replaceExistingDecision: true);
        break;
      default:
        await _openMenuBuilder();
        break;
    }
  }

  Future<void> _handleSurprise() async {
    final mode = await Navigator.push<FoodMode>(
      context,
      MaterialPageRoute(builder: (_) => const SurpriseModeRoulettePage()),
    );
    if (mode != null && mounted) {
      await _openMode(mode);
    }
  }

  Future<void> _openMode(FoodMode mode, {bool replaceExistingDecision = false}) async {
    final selected = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => FoodModePage(
          mode: mode,
          planDate: _selectedDate,
          replaceExistingDecision: replaceExistingDecision,
          onNavigateToToday: widget.onNavigateToToday ??
              (widget.onNavigateToTab == null ? null : () => widget.onNavigateToTab!(0)),
        ),
      ),
    );
    if (selected == true && mounted) await load();
  }

  Future<void> _askPartnerToDecide() async {
    if (_loadingDecisionMessage) return;
    setState(() => _loadingDecisionMessage = true);
    try {
      final connection = await _collaborationRepository.connectionInfo();
      if (!mounted) return;
      final connected = connection?.isConnected == true;
      if (!connected) {
        await _showNoConnectionDialog();
        return;
      }
      await _collaborationRepository.sendDecisionMessage(
        type: 'ask',
        planDate: _selectedDate,
      );
      if (!mounted) return;
      AppFeedback.showSnackBar(context, 
        const SnackBar(content: Text('Nachricht „Entscheide Du“ gesendet.')),
      );
    } catch (error) {
      if (!mounted) return;
      final errorText = error.toString().toLowerCase();
      if (errorText.contains('keine zweite person ist verbunden') ||
          errorText.contains('keine verbindung zu einer zweiten person')) {
        await _showNoConnectionDialog();
      } else {
        AppFeedback.showSnackBar(context, 
          SnackBar(content: Text(friendlyError(error))),
        );
      }
    } finally {
      if (mounted) setState(() => _loadingDecisionMessage = false);
    }
  }

  Future<void> _shareMenu() async {
    final current = plan;
    if (current == null || !current.isRecipe || current.menuCourses.isEmpty) return;
    final starters = current.menuCourses.where((course) =>
        course['course'] == 'starter' && course['selected'] != false).toList();
    final desserts = current.menuCourses.where((course) =>
        course['course'] == 'dessert' && course['selected'] != false).toList();
    final lines = <String>[
      'Mein Menü für heute',
      '',
      if (starters.isNotEmpty) ...[
        'Vorspeise',
        ...starters.map((course) => '• ${course['name'] ?? 'Rezept'}'),
        '',
      ],
      'Hauptspeise',
      '• ${current.name}',
      if (desserts.isNotEmpty) ...[
        '',
        'Nachtisch',
        ...desserts.map((course) => '• ${course['name'] ?? 'Rezept'}'),
      ],
    ];
    final message = [
      '*Mein Menü für heute*',
      '',
      if (starters.isNotEmpty) ...[
        '*Vorspeise*',
        ...starters.map((course) => '• ${course['name'] ?? 'Rezept'}'),
        '',
      ],
      '*Hauptspeise*',
      '• ${current.name}',
      if (desserts.isNotEmpty) ...[
        '',
        '*Nachtisch*',
        ...desserts.map((course) => '• ${course['name'] ?? 'Rezept'}'),
      ],
    ].join('\n');
    await SharePlus.instance.share(ShareParams(text: message));
  }

  Future<void> _shareTodayDecision() async {
    if (_loadingDecisionMessage || plan == null || plan!.status == 'cooked') return;
    setState(() => _loadingDecisionMessage = true);
    try {
      final connection = await _collaborationRepository.connectionInfo();
      if (!mounted) return;
      final connected = connection?.isConnected == true;
      if (!connected) {
        await _showNoConnectionDialog();
        return;
      }
      await _collaborationRepository.sendDecisionMessage(
        type: 'share',
        decisionType: plan!.decisionType,
        decisionValue: plan!.decisionValue,
        decisionName: plan!.displayTitle,
        imageUrl: plan!.imageUrl,
        recipeId: plan!.recipeId,
        servings: plan!.servings,
        sourcePlanId: plan!.id,
      );
      if (!mounted) return;
      AppFeedback.showSnackBar(context, 
        const SnackBar(content: Text('Deine Entscheidung wurde geteilt.')),
      );
    } catch (error) {
      if (!mounted) return;
      AppFeedback.showSnackBar(context, SnackBar(content: Text(friendlyError(error))));
    } finally {
      if (mounted) setState(() => _loadingDecisionMessage = false);
    }
  }


  Future<void> _showNoConnectionDialog() async {
    final openConnection = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Keine Verbindung vorhanden'),
        content: const Text(
          'Noch keine Connection vorhanden. Für „Entscheide Du“ brauchst du eine Verbindung zu einem anderen Schmackofatz-Benutzer. Du kannst jetzt eine Connection aufbauen.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Abbrechen'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(dialogContext, true),
            icon: const Icon(Icons.link_rounded),
            label: const Text('Jetzt Connection aufbauen'),
          ),
        ],
      ),
    );
    if (openConnection != true || !mounted) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(builder: (_) => const ConnectionPage()),
    );
  }

  Future<void> removeTodayPlan() async {
    if (plan == null) return;
    if (plan!.status == 'cooked') {
      AppFeedback.showSnackBar(context, 
        SnackBar(content: Text(_isSelectedDateToday
            ? 'Für heute ist schon alles erledigt. Deine Entscheidung ist abgeschlossen.'
            : 'Für ${_todayDateLabel()} ist diese Entscheidung bereits abgeschlossen.')),
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(_isSelectedDateToday
            ? 'Heutige Entscheidung entfernen?'
            : 'Entscheidung für ${_todayDateLabel()} entfernen?'),
        content: Text(
          plan!.isRecipe
              ? '„${plan!.displayTitle}“ wird aus deinem ${_isSelectedDateToday ? 'heutigen Plan' : 'Plan für ${_todayDateLabel()}'} entfernt. Zugehörige persönliche Rezeptartikel verschwinden ebenfalls aus der Einkaufsliste.'
              : '„${plan!.displayTitle}“ wird aus deinem ${_isSelectedDateToday ? 'heutigen Plan' : 'Plan für ${_todayDateLabel()}'} entfernt.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Entfernen'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      if (plan!.isSharedAccepted) {
        await _collaborationRepository.cancelSharedDecisionForPlan(plan!.id);
      } else {
        await repo.removeTodayPlan(plan!.id);
      }
      // The Recipes tab also shows the current Today plan. Notify it directly
      // so the "Für dich heute" marker disappears immediately, even if the
      // Supabase Realtime event arrives later.
      RecipeCollectionEvents.notifyChanged();
      await load();
      if (mounted) {
        AppFeedback.showSnackBar(context, 
          SnackBar(content: Text(_isSelectedDateToday
              ? 'Heutige Entscheidung entfernt.'
              : 'Entscheidung für ${_todayDateLabel()} entfernt.')),
        );
      }
    } catch (e) {
      if (mounted) showAppError(context, e);
    }
  }


  @override
  void dispose() {
    _dayBoundaryTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    widget.resetToTodaySignal?.removeListener(_resetToToday);
    widget.notificationDateSignal?.removeListener(_handleNotificationDateChanged);
    RecipeCollectionEvents.revision.removeListener(_onRecipeCollectionChanged);
    if (channel != null) {
      try {
        Supabase.instance.client.removeChannel(channel!);
      } on AssertionError {
        // Supabase may be unavailable in widget tests/offline previews.
      }
    }
    controller.dispose();
    super.dispose();
  }

  String _todayDateLabel() {
    final date = _dateOnly(_selectedDate);
    const weekdays = ['Mo', 'Di', 'Mi', 'Do', 'Fr', 'Sa', 'So'];
    const months = [
      'Januar',
      'Februar',
      'März',
      'April',
      'Mai',
      'Juni',
      'Juli',
      'August',
      'September',
      'Oktober',
      'November',
      'Dezember',
    ];
    return '${weekdays[date.weekday - 1]}, ${date.day}. ${months[date.month - 1]}';
  }

  PreferredSizeWidget _todayAppBar() {
    final showBackwardControls = !_isSelectedDateToday;
    return TogetherAppBar(
      automaticallyImplyLeading: false,
      title: SizedBox(
        height: 48,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 80),
              child: Text(
                _todayDateLabel(),
                textAlign: TextAlign.center,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.visible,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0,
                ),
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (showBackwardControls) ...[
                    IconButton(
                      tooltip: 'Vorherige offene Entscheidung',
                      constraints: const BoxConstraints.tightFor(width: 40, height: 48),
                      padding: EdgeInsets.zero,
                      onPressed: loading ? null : () => _jumpToOpenDecision(forward: false),
                      icon: const Icon(Icons.keyboard_double_arrow_left),
                    ),
                    IconButton(
                      tooltip: 'Vorheriger Tag',
                      constraints: const BoxConstraints.tightFor(width: 40, height: 48),
                      padding: EdgeInsets.zero,
                      onPressed: () => _shiftSelectedDate(-1),
                      icon: const Icon(Icons.chevron_left),
                    ),
                  ],
                ],
              ),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: 'Nächster Tag',
                    constraints: const BoxConstraints.tightFor(width: 40, height: 48),
                    padding: EdgeInsets.zero,
                    onPressed: () => _shiftSelectedDate(1),
                    icon: const Icon(Icons.chevron_right),
                  ),
                  IconButton(
                    tooltip: 'Nächste offene Entscheidung',
                    constraints: const BoxConstraints.tightFor(width: 40, height: 48),
                    padding: EdgeInsets.zero,
                    onPressed: loading ? null : () => _jumpToOpenDecision(forward: true),
                    icon: const Icon(Icons.keyboard_double_arrow_right),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<bool> _completeRestaurantVisit(TodayPlan selectedPlan) async {
    try {
      final completed = await repo.updateStatus(selectedPlan.id, 'cooked');
      if (!completed) {
        throw StateError('Die Tagesentscheidung konnte nicht abgeschlossen werden.');
      }
      RecipeCollectionEvents.notifyChanged();
      if (mounted) await load();
      return true;
    } catch (error) {
      if (!mounted) return false;
      AppFeedback.showSnackBar(
        context,
        SnackBar(content: Text(friendlyError(error))),
      );
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final Widget page;
    if (loading) {
      page = TogetherScaffold(
        backgroundType: TogetherBackgroundType.home,
        respectTopSafeArea: true,
        appBar: _todayAppBar(),
        body: const Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'love',
                style: TextStyle(
                  color: AppDesign.mutedText,
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                ),
              ),
              SizedBox(height: 4),
              Text('❤️', style: TextStyle(fontSize: 18)),
            ],
          ),
        ),
      );
    } else if (loadError != null) {
      page = TogetherScaffold(
        backgroundType: TogetherBackgroundType.home,
        respectTopSafeArea: true,
        appBar: _todayAppBar(),
        body: SafeArea(
          child: AppErrorView(error: loadError!, onRetry: load),
        ),
      );
    } else {
      page = TogetherScaffold(
        backgroundType: TogetherBackgroundType.home,
        respectTopSafeArea: true,
        appBar: _todayAppBar(),
        body: SafeArea(
          bottom: false,
          child: RefreshIndicator(
            onRefresh: load,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragUpdate: (details) {
                setState(() {
                  _dragOffset = (_dragOffset + details.delta.dx).clamp(
                    -MediaQuery.sizeOf(context).width * 0.8,
                    MediaQuery.sizeOf(context).width * 0.8,
                  );
                });
              },
              onHorizontalDragEnd: (details) {
                final velocity = details.primaryVelocity ?? 0;
                final width = MediaQuery.sizeOf(context).width;
                final draggedFarEnough = _dragOffset.abs() >= width * 0.18;
                final flicked = velocity.abs() >= 180;
                final shouldChangeDate = draggedFarEnough || flicked;
                final direction = _dragOffset.abs() >= width * 0.08
                    ? (_dragOffset < 0 ? 1 : -1)
                    : (velocity < 0 ? 1 : -1);
                setState(() => _dragOffset = 0);
                if (shouldChangeDate) _shiftSelectedDate(direction);
              },
              onHorizontalDragCancel: () {
                setState(() => _dragOffset = 0);
              },
              child: Transform.translate(
                offset: Offset(_dragOffset, 0),
                child: Center(
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 320),
                  switchInCurve: Curves.easeOutCubic,
                  switchOutCurve: Curves.easeInCubic,
                  transitionBuilder: (child, animation) {
                    return AnimatedBuilder(
                      animation: animation,
                      builder: (context, _) {
                        final direction = _pageTransitionDirection.toDouble();
                        final isOutgoing = animation.status == AnimationStatus.reverse;
                        final progress = Curves.easeInOutCubic.transform(animation.value);
                        final remaining = 1 - progress;
                        final horizontalOffset = isOutgoing
                            ? -direction * remaining
                            : direction * remaining;
                        return ClipRect(
                          child: FractionalTranslation(
                            translation: Offset(horizontalOffset, 0),
                            child: child,
                          ),
                        );
                      },
                    );
                  },
                  child: SingleChildScrollView(
                    key: ValueKey<DateTime>(_displayedDate),
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.fromLTRB(16, 18, 16, 18),
                    child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_pendingDecisionShare != null) ...[
                      _IncomingDecisionShareCard(
                        share: _pendingDecisionShare!,
                        partnerDisplayName: _partnerDisplayName,
                        busy: _decisionShareActionInFlight,
                        onAccept: _acceptPendingDecisionShare,
                        onReject: _rejectPendingDecisionShare,
                      ),
                      const SizedBox(height: 14),
                    ],
                    if (_pendingDecisionShare == null) ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 560),
                      child: plan == null
                          ? _TodayDecisionCard(
                              onCook: () => _openMode(FoodMode.cook),
                              onOrder: () => _openMode(FoodMode.order),
                              onDineOut: () => _openMode(FoodMode.dineOut),
                              onSurprise: _handleSurprise,
                              onDecide: _askPartnerToDecide,
                            )
                          : _TodayResultCard(
                              plan: plan!,
                              onEditDecision: _editTodayDecision,
                              onCancel: removeTodayPlan,
                              onShare: plan!.status == 'cooked' || plan!.isShared ? null : _shareTodayDecision,
                              onShareMenu: plan!.menuCourses.isEmpty ? null : _shareMenu,
                              onOpenOrder: plan!.decisionType == 'order' && plan!.status != 'cooked'
                                  ? () {
                                      Navigator.push(
                                        context,
                                        MaterialPageRoute(
                                          builder: (_) => DeliveryServicesPage(
                                            planId: plan!.id,
                                          ),
                                        ),
                                      );
                                    }
                                  : plan!.decisionType == 'dine_out'
                                       ? () async {
                                           final restaurant = plan!.restaurantData;
                                           final done = await showRestaurantDetailsDialog(
                                             context,
                                             restaurant,
                                             onCompleteVisit: () => _completeRestaurantVisit(plan!),
                                           );
                                           if (done != true) return;
                                           if ((restaurant['name']?.toString().trim() ?? '').isNotEmpty) {
                                             final favoritesRepository = RestaurantFavoritesRepository();
                                             final alreadyFavorite = await favoritesRepository.contains(restaurant);
                                             if (!alreadyFavorite) {
                                               final saveAsFavorite = await showDialog<bool>(
                                                 context: context,
                                                 builder: (dialogContext) => AlertDialog(
                                                   title: const Text('Restaurant als Favorit speichern?'),
                                                   content: Text('${plan!.restaurantName} wird dauerhaft unter Einstellungen > Restaurant gespeichert.'),
                                                   actions: [
                                                     TextButton(
                                                       onPressed: () => Navigator.pop(dialogContext, false),
                                                       child: const Text('Nein, abschließen'),
                                                     ),
                                                     FilledButton.icon(
                                                       onPressed: () => Navigator.pop(dialogContext, true),
                                                       icon: const Icon(Icons.favorite_rounded),
                                                       label: const Text('Als Favorit speichern'),
                                                     ),
                                                   ],
                                                 ),
                                               );
                                               if (saveAsFavorite == true) {
                                                 try {
                                                   await favoritesRepository.add(restaurant);
                                                   if (!mounted) return;
                                                   AppFeedback.showSnackBar(context,
                                                     const SnackBar(content: Text('Restaurant als Favorit gespeichert.')),
                                                   );
                                                 } catch (error) {
                                                   if (!mounted) return;
                                                   AppFeedback.showSnackBar(context,
                                                     SnackBar(content: Text(friendlyError(error))),
                                                   );
                                                   return;
                                                 }
                                               }
                                             }
                                           }
                                         }
: null,
                              onOpenRecipe: plan!.isRecipe && plan!.status != 'cooked'
                                  ? () async {
                                      await Navigator.push(
                                        context,
                                        MaterialPageRoute(
                                          builder: (_) => RecipeDetailPage(
                                            recipeId: plan!.recipeId!,
                                            canMarkCooked: _isSelectedDateToday,
                                            viewingTodaySelection: true,
                                            planDate: _selectedDate,
                                            onTodayPlanChanged: load,
                                          ),
                                        ),
                                      );
                                      if (mounted) await load();
                                    }
                                  : null,
                              onOpenCourse: (recipeId) async {
                                await Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                    builder: (_) => RecipeDetailPage(
                                      recipeId: recipeId,
                                      canMarkCooked: _isSelectedDateToday && plan!.status != 'cooked',
                                      viewingTodaySelection: true,
                                      planDate: _selectedDate,
                                      onTodayPlanChanged: load,
                                    ),
                                  ),
                                );
                                if (mounted) await load();
                              },
                              onOpenDecisionTitle: () {
                                if (plan!.isRecipe && plan!.recipeId != null) {
                                  Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => RecipeDetailPage(
                                        recipeId: plan!.recipeId!,
                                        canMarkCooked: _isSelectedDateToday && plan!.status != 'cooked',
                                        viewingTodaySelection: true,
                                        planDate: _selectedDate,
                                        onTodayPlanChanged: load,
                                      ),
                                    ),
                                  ).then((_) {
                                    if (mounted) load();
                                  });
                                } else if (plan!.decisionType == 'dine_out') {
                                  () async {
                                    final restaurant = plan!.restaurantData;
                                    final favoritesRepository = RestaurantFavoritesRepository();
                                    try {
                                      final isFavorite = await favoritesRepository.contains(restaurant);
                                      if (!mounted) return;
                                      await showRestaurantDetailsDialog(
                                        context,
                                        restaurant,
                                        isFavorite: isFavorite,
                                        onToggleFavorite: (currentlyFavorite) async {
                                          try {
                                            if (currentlyFavorite) {
                                              await favoritesRepository.remove(restaurant);
                                              return false;
                                            }
                                            await favoritesRepository.add(restaurant);
                                            return true;
                                          } catch (error) {
                                            if (mounted) {
                                              AppFeedback.showSnackBar(
                                                context,
                                                SnackBar(content: Text(friendlyError(error))),
                                              );
                                            }
                                            return currentlyFavorite;
                                          }
                                        },
                                        onCompleteVisit: _isSelectedDateToday && plan!.status != 'cooked'
                                            ? () => _completeRestaurantVisit(plan!)
                                            : null,
                                      );
                                    } catch (error) {
                                      if (!mounted) return;
                                      AppFeedback.showSnackBar(
                                        context,
                                        SnackBar(content: Text(friendlyError(error))),
                                      );
                                    }
                                  }();
                                } else if (plan!.decisionType == 'order') {
                                  Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => DeliveryServicesPage(planId: plan!.id),
                                    ),
                                  );
                                }
                              },
                            ),
                    ),
                  ],
                    ),
                  ),
                ),
              ),
              ),
            ),
          ),
        ),
      );
    }

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarColor: AppDesign.surface,
        statusBarIconBrightness: Brightness.dark,
        statusBarBrightness: Brightness.light,
        systemNavigationBarColor: AppDesign.surface,
        systemNavigationBarIconBrightness: Brightness.dark,
      ),
      child: page,
    );
  }


}

class _IncomingDecisionShareCard extends StatelessWidget {
  final DecisionShare share;
  final bool busy;
  final VoidCallback onAccept;
  final VoidCallback onReject;
  final String? partnerDisplayName;

  const _IncomingDecisionShareCard({
    required this.share,
    required this.busy,
    required this.onAccept,
    required this.onReject,
    this.partnerDisplayName,
  });

  String get _decisionLabel {
    switch (share.decisionType) {
      case 'dine_out':
        return 'Wir gehen essen';
      case 'order':
        return 'Wir bestellen';
      case 'cook':
      case 'recipe':
        return 'Wir kochen';
      default:
        final name = share.decisionName?.trim();
        if (name != null && name.isNotEmpty) return name;
        return 'Entscheidung für diesen Tag';
    }
  }

  Map<String, dynamic>? get _restaurantData {
    if (share.decisionType != 'dine_out') return null;
    final raw = share.decisionValue?.trim();
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final payload = Map<String, dynamic>.from(decoded);
      // Some dine-out decisions are stored in an import envelope with the
      // actual restaurant nested under "restaurant". Unwrap it just like
      // TodayPlan.restaurantData does, so the receiving card gets the same
      // name and cuisine as the sender's card.
      final nestedRestaurant = payload['restaurant'];
      if (nestedRestaurant is Map) {
        return Map<String, dynamic>.from(nestedRestaurant);
      }
      return payload;
    } catch (_) {
      // Older shares may store only the restaurant name.
    }
    return null;
  }

  String? get _restaurantName {
    final data = _restaurantData;
    final name = data?['name']?.toString().trim();
    if (name != null && name.isNotEmpty) return name;
    final raw = share.decisionValue?.trim();
    if (raw != null && raw.isNotEmpty && !raw.startsWith('{')) return raw;
    final sharedTitle = share.decisionName?.trim();
    if (sharedTitle != null && sharedTitle.isNotEmpty) {
      final separator = sharedTitle.indexOf('·');
      if (separator >= 0 && separator + 1 < sharedTitle.length) {
        final titleName = sharedTitle.substring(separator + 1).trim();
        if (titleName.isNotEmpty) return titleName;
      }
    }
    return null;
  }

  String? get _cuisine {
    final data = _restaurantData;
    final cuisine = (data?['cuisine'] ?? data?['category'] ?? data?['cuisine_type'])
        ?.toString()
        .trim();
    return cuisine == null || cuisine.isEmpty ? null : cuisine;
  }

  String? get _orderCategory {
    if (share.decisionType != 'order') return null;
    final value = share.decisionValue?.trim();
    if (value != null && value.isNotEmpty && !value.startsWith('{')) return value;
    final title = share.decisionName?.trim();
    if (title != null && title.isNotEmpty) {
      final separator = title.indexOf('·');
      final category = separator >= 0 ? title.substring(separator + 1).trim() : title;
      if (category.isNotEmpty && category.toLowerCase() != 'wir bestellen') return category;
    }
    return null;
  }

  String? get _sharedRecipeName {
    if (share.decisionType == 'dine_out') return null;
    final title = share.decisionName?.trim();
    if (title != null && title.isNotEmpty) {
      // Older clients sometimes send the full decision title rather than the
      // bare recipe name. Keep only the recipe part in that case.
      final separator = title.indexOf('·');
      final name = separator >= 0 ? title.substring(separator + 1).trim() : title;
      if (name.isNotEmpty && name.toLowerCase() != 'wir kochen') return name;
    }
    final value = share.decisionValue?.trim();
    if (value != null && value.isNotEmpty && !value.startsWith('{')) return value;
    return null;
  }

  String _planDateLabel() {
    const months = ['Januar', 'Februar', 'März', 'April', 'Mai', 'Juni', 'Juli', 'August', 'September', 'Oktober', 'November', 'Dezember'];
    return '${share.planDate.day}. ${months[share.planDate.month - 1]}';
  }

  @override
  Widget build(BuildContext context) {
    final isDineOut = share.decisionType == 'dine_out';
    final isRecipe = share.decisionType == 'cook' ||
        share.decisionType == 'recipe' ||
        (share.recipeId?.trim().isNotEmpty == true);
    final restaurantName = _restaurantName;
    final cuisine = _cuisine;
    final sharedRecipeName = _sharedRecipeName;
    final orderCategory = _orderCategory;

    return Card(
      color: AppDesign.surface.withValues(alpha: 0.98),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 18, 18, 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(Icons.people_alt_rounded, color: AppDesign.primaryDark),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    partnerDisplayName?.isNotEmpty == true ? partnerDisplayName! : 'Geteilte Entscheidung',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w800,
                          color: AppDesign.primaryDark,
                        ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Hat für den ${_planDateLabel()} entschieden.',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 14),
            if (isDineOut) ...[
              Text(
                'Wir gehen essen',
                textAlign: TextAlign.left,
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: AppDesign.primaryDark,
                    ),
              ),
              const SizedBox(height: 12),
              ClipRRect(
                borderRadius: BorderRadius.circular(22),
                child: Image.asset(
                  FoodChoiceAssetService.assetFor(FoodMode.dineOut, cuisine ?? '') ??
                      'assets/together/clean/icons/icon_restaurant.png',
                  height: 180,
                  width: double.infinity,
                  fit: BoxFit.cover,
                ),
              ),
              const SizedBox(height: 12),
              if (cuisine != null) ...[
                Text(
                  cuisine,
                  textAlign: TextAlign.left,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: AppDesign.primaryDark.withValues(alpha: 0.72),
                      ),
                ),
                const SizedBox(height: 6),
              ],
              if (restaurantName != null) ...[
                const SizedBox(height: 6),
                Text(
                  restaurantName,
                  textAlign: TextAlign.left,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: AppDesign.text,
                      ),
                ),
              ],
            ] else if (share.decisionType == 'order') ...[
              Text(
                'Wir bestellen',
                textAlign: TextAlign.left,
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: AppDesign.primaryDark,
                    ),
              ),
              const SizedBox(height: 12),
              ClipRRect(
                borderRadius: BorderRadius.circular(22),
                child: orderCategory == null
                    ? (share.imageUrl != null && share.imageUrl!.trim().isNotEmpty
                        ? Image.network(share.imageUrl!, height: 180, width: double.infinity, fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => Image.asset('assets/together/clean/icons/icon_delivery.png', height: 180, width: double.infinity, fit: BoxFit.contain))
                        : Image.asset('assets/together/clean/icons/icon_delivery.png', height: 180, width: double.infinity, fit: BoxFit.contain))
                    : Image.asset(
                        FoodChoiceAssetService.assetFor(FoodMode.order, orderCategory) ?? 'assets/together/clean/icons/icon_delivery.png',
                        height: 180, width: double.infinity, fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => Image.asset('assets/together/clean/icons/icon_delivery.png', height: 180, width: double.infinity, fit: BoxFit.contain)),
              ),
              const SizedBox(height: 12),
              if (orderCategory != null)
                Text(
                  orderCategory,
                  textAlign: TextAlign.left,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: AppDesign.primaryDark.withValues(alpha: 0.72),
                      ),
                ),
            ] else ...[
              Text(
                _decisionLabel,
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
              ),
              if (share.imageUrl != null && share.imageUrl!.trim().isNotEmpty) ...[
                const SizedBox(height: 14),
                ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: Image.network(
                    share.imageUrl!,
                    height: 180,
                    width: double.infinity,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                  ),
                ),
              ],
              if (isRecipe && sharedRecipeName != null) ...[
                const SizedBox(height: 12),
                Text(
                  'Rezept',
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: AppDesign.primaryDark,
                        fontWeight: FontWeight.w700,
                      ),
                ),
                const SizedBox(height: 4),
                Text(
                  sharedRecipeName,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        color: AppDesign.text,
                        fontWeight: FontWeight.w700,
                      ),
                ),
              ],
            ],
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: busy ? null : onReject,
                    child: const Text('Ablehnen'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    onPressed: busy ? null : onAccept,
                    child: const Text('Übernehmen'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

double _todayDecisionCardHeight(BuildContext context) {
  final screenWidth = MediaQuery.sizeOf(context).width;
  final cardWidth = (screenWidth - 32).clamp(0.0, 560.0).toDouble();
  final gap = screenWidth >= 700 ? 14.0 : 10.0;
  final horizontalPadding = screenWidth >= 700 ? 24.0 : 16.0;
  final gridWidth = (cardWidth - 8 - horizontalPadding * 2)
      .clamp(0.0, double.infinity)
      .toDouble();
  final tileWidth = (gridWidth - gap) / 2;
  final gridHeight = 2 * (tileWidth / 1.06) + gap;

  // Card padding, grid spacing, "Entscheide Du" button and Card margin.
  return 18 + 14 + gridHeight + 16 + 76 + 20 + 8 + 28;
}

class _TodayDecisionCard extends StatelessWidget {
  final VoidCallback onCook;
  final VoidCallback onOrder;
  final VoidCallback onDineOut;
  final VoidCallback onSurprise;
  final VoidCallback onDecide;

  const _TodayDecisionCard({
    required this.onCook,
    required this.onOrder,
    required this.onDineOut,
    required this.onSurprise,
    required this.onDecide,
  });

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final gap = width >= 700 ? 14.0 : 10.0;
    final padding = width >= 700 ? 24.0 : 16.0;

    return SizedBox(
      height: _todayDecisionCardHeight(context),
      child: Card(
        color: AppDesign.surface.withValues(alpha: 0.97),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: EdgeInsets.fromLTRB(padding, 18, padding, 20),
          child: Column(
            children: [
              // The four decision modes live together in their own surface.
              Expanded(
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: AppDesign.surfaceSoft.withValues(alpha: 0.72),
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(
                      color: AppDesign.divider.withValues(alpha: 0.55),
                    ),
                  ),
                  child: GridView.count(
                    crossAxisCount: 2,
                    crossAxisSpacing: gap,
                    mainAxisSpacing: gap,
                    childAspectRatio: 1.06,
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    children: [
                      _TodayChoiceImage(
                        asset: 'assets/together/clean/icons/icon_cooking.png',
                        label: 'Wir kochen',
                        onTap: onCook,
                      ),
                      _TodayChoiceImage(
                        asset: 'assets/together/clean/icons/icon_delivery.png',
                        label: 'Wir bestellen',
                        onTap: onOrder,
                      ),
                      _TodayChoiceImage(
                        asset: 'assets/together/clean/icons/icon_restaurant.png',
                        label: 'Wir gehen essen',
                        onTap: onDineOut,
                      ),
                      _TodayChoiceImage(
                        asset: 'assets/together/clean/icons/icon_surprise.png',
                        label: 'Überrasch mich',
                        onTap: onSurprise,
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              // The partner-decision action is visually separated from the grid.
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: AppDesign.surface,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(
                    color: AppDesign.divider.withValues(alpha: 0.75),
                  ),
                ),
                child: Material(
                  color: Colors.transparent,
                  borderRadius: BorderRadius.circular(22),
                  child: InkWell(
                    onTap: onDecide,
                    borderRadius: BorderRadius.circular(22),
                    child: Ink(
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          begin: Alignment.centerLeft,
                          end: Alignment.centerRight,
                          colors: [
                            Color(0xFFFFA24A),
                            Color(0xFFFF783E),
                          ],
                        ),
                        borderRadius: BorderRadius.circular(22),
                        boxShadow: const [
                          BoxShadow(
                            color: Color(0x30FF783E),
                            blurRadius: 14,
                            offset: Offset(0, 6),
                          ),
                        ],
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 15,
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 46,
                              height: 46,
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.22),
                                borderRadius: BorderRadius.circular(15),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.35),
                                ),
                              ),
                              child: const Icon(
                                Icons.people_alt_rounded,
                                color: Colors.white,
                                size: 25,
                              ),
                            ),
                            const SizedBox(width: 14),
                            const Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    'Entscheide Du',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 18,
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: 0.1,
                                    ),
                                  ),
                                  SizedBox(height: 3),
                                  Text(
                                    'Deine Connection um eine Wahl bitten',
                                    style: TextStyle(
                                      color: Color(0xFFFFF5EC),
                                      fontSize: 12,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            const Icon(
                              Icons.arrow_forward_rounded,
                              color: Colors.white,
                              size: 22,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TodayResultCard extends StatelessWidget {
  final TodayPlan plan;
  final VoidCallback? onEditDecision;
  final VoidCallback? onOpenRecipe;
  final VoidCallback? onOpenOrder;
  final ValueChanged<String> onOpenCourse;
  final VoidCallback onOpenDecisionTitle;
  final VoidCallback onCancel;
  final VoidCallback? onShare;
  final VoidCallback? onShareMenu;

  const _TodayResultCard({
    required this.plan,
    required this.onEditDecision,
    required this.onOpenRecipe,
    required this.onOpenOrder,
    required this.onOpenCourse,
    required this.onOpenDecisionTitle,
    required this.onCancel,
    required this.onShare,
    required this.onShareMenu,
  });

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final screenHeight = MediaQuery.sizeOf(context).height;
    final compactScale = (screenHeight / 760).clamp(0.82, 1.0).toDouble();
    final titleSize = (width >= 700 ? 38.0 : 29.0) * compactScale;
    final imageHeight = (width >= 700 ? 180.0 : 148.0) * compactScale;
    final modeLabel = switch (plan.decisionType) {
      'order' => 'HEUTE BESTELLEN',
      'dine_out' => 'HEUTE ESSEN GEHEN',
      _ => 'HEUTE KOCHEN',
    };
    final categoryLabel = switch (plan.decisionType) {
      'order' => 'WÄHLE DEIN LIEFERDIENST',
      'dine_out' => plan.restaurantCuisine,
      _ => plan.isRecipe ? 'REZEPT' : 'ÜBERRASCHUNG',
    };
    final title = switch (plan.decisionType) {
      'order' => plan.decisionValue?.trim().isNotEmpty == true
          ? plan.decisionValue!.trim()
          : 'Auswahl',
      'dine_out' => plan.restaurantName.trim().isNotEmpty
          ? plan.restaurantName
          : (plan.restaurantCuisine ?? plan.displayTitle),
      _ => plan.displayTitle,
    };
    final image = plan.isRecipe
        ? (plan.imageUrl != null && plan.imageUrl!.trim().isNotEmpty
            ? Image.network(
                plan.imageUrl!,
                height: imageHeight,
                width: double.infinity,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Image.asset(
                  'assets/together/clean/background/recipe_detail_background.png',
                  height: imageHeight,
                  width: double.infinity,
                  fit: BoxFit.cover,
                ),
              )
            : Image.asset(
                'assets/together/clean/background/recipe_detail_background.png',
                height: imageHeight,
                width: double.infinity,
                fit: BoxFit.cover,
              ))
        : plan.decisionType == 'order'
            ? Image.asset(
                FoodChoiceAssetService.assetFor(
                      FoodMode.order,
                      plan.decisionValue ?? '',
                    ) ??
                    'assets/together/clean/icons/icon_delivery.png',
                height: imageHeight,
                width: double.infinity,
                fit: BoxFit.cover,
              )
            : Image.asset(
                FoodChoiceAssetService.assetFor(
                      FoodMode.dineOut,
                      plan.restaurantCuisine ?? '',
                    ) ??
                    'assets/together/clean/icons/icon_restaurant.png',
                height: imageHeight,
                width: double.infinity,
                fit: BoxFit.cover,
              );


    return SizedBox(
      height: _todayDecisionCardHeight(context),
      child: Card(
        color: AppDesign.surface.withValues(alpha: 0.97),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(28),
          side: plan.isSharedAccepted
              ? const BorderSide(color: Color(0xFFD4B342), width: 1.2)
              : BorderSide.none,
        ),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            width >= 700 ? 28 : 18,
            18,
            width >= 700 ? 28 : 18,
            10,
          ),
          child: Column(
            children: [
              _TodayDecisionCardHeader(
                modeLabel: modeLabel,
                image: image,
                isShared: plan.isSharedAccepted,
                onEditDecision: onEditDecision,
                onShareMenu: onShareMenu,
              ),
              Expanded(
                child: _TodayDecisionCardContent(
                  categoryLabel: categoryLabel,
                  title: title,
                  titleSize: titleSize,
                  compactScale: compactScale,
                  supportingLines: plan.decisionType == 'dine_out'
                      ? [plan.restaurantAddress, plan.restaurantCity]
                          .whereType<String>()
                          .map((line) => line.trim())
                          .where((line) => line.isNotEmpty)
                          .toList(growable: false)
                      : const <String>[] ,
                  onTitleTap: onOpenDecisionTitle,
                  menuCourses: plan.menuCourses,
                  onOpenCourse: onOpenCourse,
                  centerSelection: plan.decisionType == 'order' || plan.decisionType == 'dine_out' || (plan.isRecipe && plan.menuCourses.isEmpty),
                ),
              ),
              _TodayDecisionCardActions(
                isCompleted: plan.status == 'cooked',
                onShare: onShare,
                onCancel: onCancel,
              ),
            ],
          ),
        ),
      ),
    );
  }
}


class _TodayDecisionCardHeader extends StatelessWidget {
  final String modeLabel;
  final Widget image;
  final bool isShared;
  final VoidCallback? onEditDecision;
  final VoidCallback? onShareMenu;

  const _TodayDecisionCardHeader({
    required this.modeLabel,
    required this.image,
    required this.isShared,
    required this.onEditDecision,
    required this.onShareMenu,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            height: 28,
            width: double.infinity,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: (onEditDecision != null || onShareMenu != null) ? 34 : 8),
                  child: Text(
                    modeLabel,
                    textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: AppDesign.secondaryText,
                        fontSize: 18,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.3,
                      ),
                  ),
                ),
                if (onShareMenu != null)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: IconButton(
                      tooltip: 'Gesamtes Menü teilen',
                      onPressed: onShareMenu,
                      icon: const Icon(Icons.share_rounded, size: 20),
                      color: AppDesign.iconGold,
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(width: 32, height: 28),
                    ),
                  ),
                if (onEditDecision != null)
                  Align(
                    alignment: Alignment.centerRight,
                    child: IconButton(
                      tooltip: 'Tagesentscheidung ändern',
                      onPressed: onEditDecision,
                      icon: const Icon(Icons.edit_outlined, size: 20),
                      color: onShareMenu != null ? AppDesign.iconGold : AppDesign.primaryDark,
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(width: 32, height: 28),
                    ),
                  ),
                if (isShared && onShareMenu == null)
                  const Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: EdgeInsets.only(left: 4),
                      child: Icon(
                        Icons.people_alt_rounded,
                        color: Color(0xFFD4B342),
                        size: 22,
                        semanticLabel: 'Gemeinsame Tagesentscheidung',
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          ClipRRect(
            borderRadius: BorderRadius.circular(22),
            child: image,
          ),
        ],
      ),
    );
  }
}

class _TodayDecisionCardContent extends StatelessWidget {
  final String? categoryLabel;
  final String title;
  final double titleSize;
  final double compactScale;
  final List<String> supportingLines;
  final VoidCallback onTitleTap;
  final ValueChanged<String> onOpenCourse;
  final bool centerSelection;
  final List<Map<String, dynamic>> menuCourses;

  const _TodayDecisionCardContent({
    required this.categoryLabel,
    required this.title,
    required this.titleSize,
    required this.compactScale,
    required this.supportingLines,
    required this.onTitleTap,
    required this.onOpenCourse,
    required this.centerSelection,
    required this.menuCourses,
  });

  @override
  Widget build(BuildContext context) {
    final isCenteredSelection = centerSelection;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 4, vertical: 6 * compactScale),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (categoryLabel != null && categoryLabel!.trim().isNotEmpty) ...[
            SizedBox(height: 12 * compactScale),
            Text(
              categoryLabel!.trim().toUpperCase(),
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                color: AppDesign.secondaryText,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.3,
              ),
            ),
          ],
          if (isCenteredSelection)
            Expanded(
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildTitle(context),
                    if (supportingLines.isNotEmpty) ...[
                      SizedBox(height: 10 * compactScale),
                      for (final line in supportingLines)
                        Padding(
                          padding: EdgeInsets.symmetric(vertical: 1 * compactScale),
                          child: SizedBox(
                            width: double.infinity,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.center,
                              child: Text(
                                line,
                                textAlign: TextAlign.center,
                                maxLines: 1,
                                softWrap: false,
                                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                  color: AppDesign.secondaryText,
                                  fontSize: 14 * compactScale,
                                  fontWeight: FontWeight.w500,
                                  height: 1.2,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            )
          else ...[
            SizedBox(height: 6 * compactScale),
            _buildTitle(context),
            if (menuCourses.isNotEmpty) ...[
              SizedBox(height: 14 * compactScale),
              for (final course in menuCourses)
                Padding(
                  padding: EdgeInsets.symmetric(vertical: 4 * compactScale),
                  child: Center(
                    child: InkWell(
                      key: ValueKey('today_menu_course_${course['course']}'),
                      onTap: () {
                        final recipeId = course['recipe_id']?.toString();
                        if (recipeId != null && recipeId.isNotEmpty) onOpenCourse(recipeId);
                      },
                      borderRadius: BorderRadius.circular(10),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              course['course'] == 'starter' ? Icons.soup_kitchen_rounded : Icons.cake_rounded,
                              color: AppDesign.iconGold,
                              size: 18 * compactScale,
                            ),
                            SizedBox(width: 8 * compactScale),
                            Flexible(
                              child: Text(
                                '${course['course'] == 'starter' ? 'Vorspeise' : 'Nachtisch'} · ${course['name'] ?? 'Rezept'}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                  fontSize: 14 * compactScale,
                                  fontWeight: FontWeight.w700,
                                  color: AppDesign.primaryDark,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildTitle(BuildContext context) => Padding(
    padding: EdgeInsets.symmetric(horizontal: 6, vertical: 3 * compactScale),
    child: InkWell(
      onTap: onTitleTap,
      borderRadius: BorderRadius.circular(12),
      child: Text(
        title,
        textAlign: TextAlign.center,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.displaySmall?.copyWith(
          fontSize: titleSize,
          height: 1.05,
          fontWeight: FontWeight.w800,
          color: AppDesign.primaryDark,
        ),
      ),
    ),
  );
}

class _TodayDecisionCardActions extends StatelessWidget {
  final bool isCompleted;
  final VoidCallback? onShare;
  final VoidCallback onCancel;

  const _TodayDecisionCardActions({
    required this.isCompleted,
    required this.onShare,
    required this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Divider(height: 1, thickness: 1, color: AppDesign.divider),
        if (isCompleted)
          Padding(
            padding: const EdgeInsets.only(top: 12, bottom: 8),
            child: Text(
              'Für heute ist alles erledigt.',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: AppDesign.secondaryText,
                    fontWeight: FontWeight.w600,
                  ),
            ),
          )
        else
          SizedBox(
            height: 43,
            child: Row(
              children: [
                Expanded(
                  child: TextButton.icon(
                    onPressed: onShare,
                    icon: const Icon(Icons.ios_share_rounded, size: 20),
                    label: const Text('Teilen'),
                    style: TextButton.styleFrom(
                      foregroundColor: AppDesign.primaryDark,
                      minimumSize: const Size(0, 43),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      visualDensity: VisualDensity.compact,
                      textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                  ),
                ),
                Container(width: 1, height: 43, color: AppDesign.divider),
                Expanded(
                  child: TextButton.icon(
                    onPressed: onCancel,
                    icon: const Icon(Icons.delete_outline_rounded, size: 20),
                    label: const Text('Entfernen'),
                    style: TextButton.styleFrom(
                      foregroundColor: AppDesign.secondaryText,
                      minimumSize: const Size(0, 43),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      visualDensity: VisualDensity.compact,
                      textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _TodayChoiceImage extends StatelessWidget {
  final String asset;
  final String label;
  final VoidCallback onTap;

  const _TodayChoiceImage({
    required this.asset,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      button: true,
      label: label,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(24),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Image.asset(
            asset,
            fit: BoxFit.contain,
            filterQuality: FilterQuality.high,
            excludeFromSemantics: true,
          ),
        ),
      ),
    );
  }
}

class _TodayServingsDialog extends StatefulWidget {
  final int initial;
  const _TodayServingsDialog({required this.initial});

  @override
  State<_TodayServingsDialog> createState() => _TodayServingsDialogState();
}

class _TodayServingsDialogState extends State<_TodayServingsDialog> {
  late int servings = widget.initial.clamp(1, 12).toInt();

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Für wie viele Personen?'),
        content: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            IconButton(tooltip: 'Weniger Portionen', onPressed: servings > 1 ? () => setState(() => servings--) : null, icon: const Icon(Icons.remove_circle_outline)),
            SizedBox(width: 110, child: Text('$servings Personen', textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleMedium)),
            IconButton(tooltip: 'Mehr Portionen', onPressed: servings < 12 ? () => setState(() => servings++) : null, icon: const Icon(Icons.add_circle_outline)),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Abbrechen')),
          FilledButton(onPressed: () => Navigator.pop(context, servings), child: const Text('Speichern')),
        ],
      );
}

class ShoppingPage extends StatefulWidget {
  final String planId;
  final String recipeName;
  final int servings;
  final bool shared;
  final VoidCallback? onCompleted;
  const ShoppingPage({super.key, required this.planId, required this.recipeName, required this.servings, this.shared = false, this.onCompleted});

  @override
  State<ShoppingPage> createState() => _ShoppingPageState();
}

class _ShoppingPageState extends State<ShoppingPage> {
  final personalRepo = PersonalTodayRepository();
  final collaborationRepo = CollaborationRepository();
  List<ShoppingItem> items = [];
  int _shoppingLoadGeneration = 0;
  bool loading = true;
  bool _showOnlyOpen = true;
  Object? loadError;
  RealtimeChannel? channel;
  @override
  void initState() {
    super.initState();
    load();
    _subscribeRealtime();
  }

  void _subscribeRealtime() {
    try {
      final client = Supabase.instance.client;
      channel = client.channel('shopping-${widget.shared ? 'shared' : 'personal'}-${widget.planId}')
        ..onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'shopping_items',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: widget.shared ? 'shared_recipe_plan_id' : 'personal_today_plan_id',
            value: widget.planId,
          ),
          callback: (_) {
            if (mounted) load();
          },
        )
        ..subscribe();
    } on AssertionError {
      // Widget tests and offline previews can mount before Supabase exists.
    }
  }

  @override
  void dispose() {
    if (channel != null) {
      try {
        Supabase.instance.client.removeChannel(channel!);
      } on AssertionError {
        // Supabase may be unavailable in widget tests/offline previews.
      }
    }
    super.dispose();
  }

  Future<void> load() async {
    final generation = ++_shoppingLoadGeneration;
    try {
      final value = widget.shared
          ? await collaborationRepo.shoppingItems(widget.planId)
          : await personalRepo.shoppingItems(widget.planId);
      if (!mounted || generation != _shoppingLoadGeneration) return;
      setState(() { items = value; loadError = null; loading = false; });
    } catch (e) {
      if (!mounted || generation != _shoppingLoadGeneration) return;
      setState(() { loading = false; loadError = e; });
    }
  }

  Future<void> toggleItem(ShoppingItem item, bool checked) async {
    final old = item.checked;
    setState(() {
      final index = items.indexWhere((i) => i.id == item.id);
      if (index != -1) {
        items[index] = ShoppingItem(id: item.id, name: item.name, quantity: item.quantity, unit: item.unit, checked: checked, foodId: item.foodId, category: item.category, source: item.source, planId: item.planId);
      }
    });
    try {
      if (widget.shared) {
        await collaborationRepo.setShoppingChecked(item.id, checked);
      } else {
        await personalRepo.setShoppingChecked(item.id, checked);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        final index = items.indexWhere((i) => i.id == item.id);
        if (index != -1) items[index] = ShoppingItem(id: item.id, name: item.name, quantity: item.quantity, unit: item.unit, checked: old, foodId: item.foodId, category: item.category, source: item.source, planId: item.planId);
      });
      showAppError(context, e);
    }
  }

  Future<void> addItem() async {
    final result = await showDialog<_ShoppingEditResult>(
      context: context,
      builder: (_) => const _ShoppingItemDialog(),
    );
    if (result == null) return;
    try {
      if (widget.shared) {
        await collaborationRepo.addShoppingItem(planId: widget.planId, name: result.name, quantity: result.quantity, unit: result.unit);
      } else {
        await personalRepo.addShoppingItem(planId: widget.planId, name: result.name, quantity: result.quantity, unit: result.unit);
      }
      await load();
    } catch (e) {
      if (mounted) showAppError(context, e);
    }
  }

  Future<void> editItem(ShoppingItem item) async {
    final result = await showDialog<_ShoppingEditResult>(
      context: context,
      builder: (_) => _ShoppingItemDialog(item: item),
    );
    if (result == null) return;
    try {
      if (widget.shared) {
        await collaborationRepo.updateShoppingItem(itemId: item.id, name: result.name, quantity: result.quantity, unit: result.unit);
      } else {
        await personalRepo.updateShoppingItem(itemId: item.id, name: result.name, quantity: result.quantity, unit: result.unit);
      }
      await load();
    } catch (e) {
      if (mounted) showAppError(context, e);
    }
  }

  Future<void> clearCompleted() async {
    final completed = items.where((item) => item.checked).toList();
    if (completed.isEmpty) return;

    try {
      for (final item in completed) {
        if (widget.shared) {
          await collaborationRepo.deleteShoppingItem(item.id);
        } else {
          await personalRepo.deleteShoppingItem(item.id);
        }
      }

      if (widget.shared) {
        await collaborationRepo.removeSharedRecipePlan(widget.planId);
      } else {
        await personalRepo.removeTodayPlan(widget.planId);
      }

      if (mounted) {
        widget.onCompleted?.call();
      }
    } catch (e) {
      if (mounted) showAppError(context, e);
    }
  }

  Future<void> deleteItem(ShoppingItem item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Artikel löschen?'),
        content: Text('„${item.name}“ wird aus ${widget.shared ? 'eurer gemeinsamen' : 'deiner'} Einkaufsliste entfernt.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Abbrechen')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('Löschen')),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      if (widget.shared) {
        await collaborationRepo.deleteShoppingItem(item.id);
      } else {
        await personalRepo.deleteShoppingItem(item.id);
      }
      await load();
    } catch (e) {
      if (mounted) showAppError(context, e);
    }
  }

  String itemLabel(ShoppingItem item) {
    final hasUnit = item.unit.trim().isNotEmpty;
    final hasQuantity = item.quantity != 1 || hasUnit;
    if (!hasQuantity) return item.name;
    final quantity = item.quantity % 1 == 0 ? item.quantity.toInt().toString() : item.quantity.toString();
    return '$quantity${hasUnit ? ' ${item.unit}' : ''} ${item.name}';
  }

  Widget _buildSharedPersonalStyle() {
    final aggregated = const ShoppingListAggregator().aggregate(items);
    final checkedCount = aggregated.where((item) => item.checked).length;
    final progress = aggregated.isEmpty ? 0.0 : checkedCount / aggregated.length;
    final visible = _showOnlyOpen
        ? aggregated.where((item) => !item.checked).toList()
        : aggregated;
    final categories = visible.map((item) => item.category.trim().isEmpty
        ? 'Weitere Zutaten'
        : item.category.trim()).toSet().toList()
      ..sort((a, b) {
        if (a == 'Weitere Zutaten') return 1;
        if (b == 'Weitere Zutaten') return -1;
        return a.toLowerCase().compareTo(b.toLowerCase());
      });
    final canComplete = aggregated.isNotEmpty && aggregated.every((item) => item.checked);
    final theme = Theme.of(context);

    return TogetherScaffold(
      backgroundType: TogetherBackgroundType.today,
      appBar: TogetherAppBar(
        title: const Text('Einkaufsliste'),
        actions: [
          AppBadge(
            label: 'Gemeinsam',
            icon: Icons.people_alt_rounded,
            backgroundColor: AppDesign.accentSoft,
            foregroundColor: AppDesign.accentDark,
          ),
        ],
      ),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: load,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 36),
                children: [
                  AppSurface(
                    padding: const EdgeInsets.fromLTRB(16, 18, 16, 14),
                    bordered: false,
                    color: AppDesign.surface,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(widget.recipeName,
                            style: theme.textTheme.titleLarge?.copyWith(
                              color: AppDesign.text,
                              fontWeight: FontWeight.w700,
                            )),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: Text('$checkedCount von ${aggregated.length} Zutaten erledigt',
                                  style: const TextStyle(color: AppDesign.text)),
                            ),
                            Text('${(progress * 100).round()}%',
                                style: const TextStyle(
                                  color: AppDesign.primaryDark,
                                  fontWeight: FontWeight.w700,
                                )),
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
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 0,
                          children: [
                            if (aggregated.any((item) => !item.checked))
                              TextButton.icon(
                                onPressed: () async {
                                  for (final item in aggregated.where((item) => !item.checked)) {
                                    for (final source in item.sources.where((source) => !source.checked)) {
                                      await toggleItem(source, true);
                                    }
                                  }
                                },
                                icon: const Icon(Icons.done_all_rounded),
                                label: const Text('Alle abhaken'),
                              ),
                            if (aggregated.any((item) => item.checked))
                              TextButton.icon(
                                onPressed: () async {
                                  for (final item in aggregated.where((item) => item.checked)) {
                                    for (final source in item.sources.where((source) => source.checked)) {
                                      await toggleItem(source, false);
                                    }
                                  }
                                },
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
                            onPressed: canComplete ? clearCompleted : null,
                            icon: const Icon(Icons.check_circle_outline_rounded),
                            label: const Text('Einkaufsliste erledigen'),
                          ),
                        ),
                        if (!canComplete) ...[
                          const SizedBox(height: 6),
                          const Text(
                            'Hake zuerst alle Zutaten ab, um die Einkaufsliste abzuschließen.',
                            style: TextStyle(color: AppDesign.secondaryText),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (aggregated.isEmpty)
                    AppSurface(
                      color: AppDesign.surface,
                      bordered: false,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 20),
                        child: Text('Für diese Einkaufsliste sind keine Zutaten vorhanden.',
                            style: theme.textTheme.bodyMedium?.copyWith(color: AppDesign.secondaryText)),
                      ),
                    )
                  else if (visible.isEmpty)
                    AppSurface(
                      color: AppDesign.surface,
                      bordered: false,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 20),
                        child: Text('Alle Zutaten sind bereits erledigt.',
                            style: theme.textTheme.bodyMedium?.copyWith(color: AppDesign.secondaryText)),
                      ),
                    )
                  else
                    AppSurface(
                      color: AppDesign.surface,
                      bordered: false,
                      padding: const EdgeInsets.fromLTRB(16, 18, 16, 14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Zutaten',
                              style: theme.textTheme.titleLarge?.copyWith(
                                color: AppDesign.text,
                                fontWeight: FontWeight.w700,
                              )),
                          for (final category in categories) ...[
                            Padding(
                              padding: const EdgeInsets.only(top: 14, bottom: 4),
                              child: Text(category,
                                  style: theme.textTheme.titleMedium?.copyWith(
                                    color: AppDesign.text,
                                    fontWeight: FontWeight.w700,
                                  )),
                            ),
                            ...visible.where((item) =>
                                (item.category.trim().isEmpty ? 'Weitere Zutaten' : item.category.trim()) == category)
                                .map((item) => Column(
                                  children: [
                                    CheckboxListTile(
                                      contentPadding: EdgeInsets.zero,
                                      value: item.checked,
                                      onChanged: (value) async {
                                        for (final source in item.sources) {
                                          if (source.checked != (value == true)) {
                                            await toggleItem(source, value == true);
                                          }
                                        }
                                      },
                                      title: Text(item.name,
                                        style: TextStyle(
                                          color: item.checked ? AppDesign.secondaryText : AppDesign.text,
                                          decoration: item.checked ? TextDecoration.lineThrough : TextDecoration.none,
                                          decorationColor: AppDesign.secondaryText,
                                        )),
                                      subtitle: item.showQuantity
                                          ? Text('${item.quantity} ${item.unit.trim().isEmpty ? 'Stück' : item.unit}'.trim(),
                                              style: TextStyle(
                                                color: AppDesign.secondaryText,
                                                decoration: item.checked ? TextDecoration.lineThrough : TextDecoration.none,
                                              ))
                                          : null,
                                      secondary: const Icon(Icons.favorite_rounded, size: 18, color: AppDesign.error),
                                    ),
                                    const Divider(height: 1, thickness: 1, color: AppDesign.surfaceMuted),
                                  ],
                                )),
                          ],
                        ],
                      ),
                    ),
                ],
              ),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.shared) {
      if (loadError != null) {
        return TogetherScaffold(
          backgroundType: TogetherBackgroundType.today,
          appBar: const TogetherAppBar(title: Text('Einkaufsliste')),
          body: AppErrorView(error: loadError!, onRetry: load),
        );
      }
      return _buildSharedPersonalStyle();
    }

    final checked = items.where((item) => item.checked).length;
    final openItems = items.where((item) => !item.checked).toList();
    final completedItems = items.where((item) => item.checked).toList();

    Map<String, List<ShoppingItem>> grouped(List<ShoppingItem> source) {
      final result = <String, List<ShoppingItem>>{};
      for (final item in source) {
        result.putIfAbsent(item.category, () => []).add(item);
      }
      return result;
    }

    final openGrouped = grouped(openItems);
    final completedGrouped = grouped(completedItems);
    for (final group in openGrouped.values) {
      group.sort((a, b) => compareGermanAlphabetically(a.name, b.name));
    }
    for (final group in completedGrouped.values) {
      group.sort((a, b) => compareGermanAlphabetically(a.name, b.name));
    }
    final sortedOpenGroups = openGrouped.entries.toList()
      ..sort((a, b) => compareGermanAlphabetically(a.key, b.key));
    final sortedCompletedGroups = completedGrouped.entries.toList()
      ..sort((a, b) => compareGermanAlphabetically(a.key, b.key));

    if (loadError != null) {
      return TogetherScaffold(
        backgroundType: TogetherBackgroundType.today,
        appBar: TogetherAppBar(title: const Text('Einkaufsliste')),
        body: AppErrorView(error: loadError!, onRetry: load),
      );
    }

    final progress = items.isEmpty ? 0.0 : checked / items.length;
    final theme = Theme.of(context);

    return TogetherScaffold(
      backgroundType: TogetherBackgroundType.today,
      appBar: TogetherAppBar(
        title: const Text('Einkaufsliste'),
        actions: [
          AppBadge(
            label: widget.shared ? 'Gemeinsam' : 'Persönlich',
            icon: widget.shared ? Icons.people_alt_rounded : Icons.person_rounded,
            backgroundColor: widget.shared ? AppDesign.accentSoft : AppDesign.primarySoft,
            foregroundColor: widget.shared ? AppDesign.accentDark : AppDesign.primaryDark,
          ),
        ],
      ),
      body: loading
          ? const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'love',
                    style: TextStyle(
                      color: AppDesign.mutedText,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  SizedBox(height: 4),
                  Text('❤️', style: TextStyle(fontSize: 18)),
                ],
              ),
            )
          : RefreshIndicator(
              onRefresh: load,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 36),
                children: [
                  AppSurface(
                    padding: const EdgeInsets.all(20),
                    bordered: false,
                    color: AppDesign.surface,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.recipeName,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            MetaPill(icon: Icons.people_outline_rounded, label: '${widget.servings} Personen'),
                            MetaPill(icon: Icons.check_circle_outline_rounded, label: '$checked von ${items.length} erledigt'),
                          ],
                        ),
                        const SizedBox(height: 16),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(AppDesign.radiusPill),
                          child: LinearProgressIndicator(value: progress, minHeight: 8),
                        ),
                        const SizedBox(height: 16),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            onPressed: addItem,
                            icon: const Icon(Icons.add_rounded),
                            label: const Text('Artikel hinzufügen'),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 18),
                  if (items.isNotEmpty && checked == items.length)
                    AppSurface(
                      color: AppDesign.secondarySurface,
                      child: Column(
                        children: [
                          const Icon(Icons.check_circle_rounded, size: 34),
                          const SizedBox(height: 10),
                          Text(
                            'Einkaufsliste vollständig erledigt',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.titleMedium?.copyWith(
                              color: AppDesign.primaryDark,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            'Alle Artikel sind abgehakt. Du kannst die Liste jetzt abschließen.',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: AppDesign.text,
                              height: 1.3,
                            ),
                          ),
                          const SizedBox(height: 14),
                          SizedBox(
                            width: double.infinity,
                            child: FilledButton.icon(
                              onPressed: clearCompleted,
                              icon: const Icon(Icons.done_all_rounded),
                              label: const Text('Einkaufsliste erledigt'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 24),
                  if (items.isEmpty)
                    AppSurface(
                      child: Column(
                        children: [
                          const Icon(Icons.shopping_basket_outlined, size: 42, color: AppDesign.mutedText),
                          const SizedBox(height: 12),
                          Text('Noch keine Artikel', style: theme.textTheme.titleMedium),
                          const SizedBox(height: 4),
                          Text('Füge etwas hinzu, wenn ihr es braucht.', textAlign: TextAlign.center, style: theme.textTheme.bodyMedium),
                        ],
                      ),
                    ),
                  if (openItems.isNotEmpty) ...[
                    AppSurface(
                      padding: const EdgeInsets.fromLTRB(14, 14, 14, 4),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'NOCH OFFEN',
                            style: theme.textTheme.labelLarge?.copyWith(
                              letterSpacing: .8,
                              color: AppDesign.primaryDark,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          const SizedBox(height: 10),
                          ...sortedOpenGroups.map(
                            (entry) => _ShoppingGroup(
                              category: entry.key,
                              items: entry.value,
                              itemLabel: itemLabel,
                              onToggle: toggleItem,
                              onEdit: editItem,
                              onDelete: deleteItem,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (completedItems.isNotEmpty) ...[
                    const SizedBox(height: 14),
                    AppSurface(
                      padding: const EdgeInsets.fromLTRB(14, 14, 14, 4),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  'ERLEDIGT',
                                  style: theme.textTheme.labelLarge?.copyWith(
                                    color: AppDesign.primaryDark,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: .8,
                                  ),
                                ),
                              ),
                              TextButton.icon(
                                onPressed: clearCompleted,
                                icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                                label: const Text('Leeren'),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          ...sortedCompletedGroups.map(
                            (entry) => _ShoppingGroup(
                              category: entry.key,
                              items: entry.value,
                              itemLabel: itemLabel,
                              onToggle: toggleItem,
                              onEdit: editItem,
                              onDelete: deleteItem,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
    );
  }
}


class _ShoppingGroup extends StatelessWidget {
  final String category;
  final List<ShoppingItem> items;
  final String Function(ShoppingItem) itemLabel;
  final Future<void> Function(ShoppingItem, bool) onToggle;
  final Future<void> Function(ShoppingItem) onEdit;
  final Future<void> Function(ShoppingItem) onDelete;

  const _ShoppingGroup({
    required this.category,
    required this.items,
    required this.itemLabel,
    required this.onToggle,
    required this.onEdit,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (category.trim().toLowerCase() != 'weitere zutaten')
              Padding(
                padding: const EdgeInsets.only(left: 4, bottom: 8),
                child: Text(
                  category.toUpperCase(),
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: AppDesign.text,
                    fontWeight: FontWeight.w800,
                    letterSpacing: .8,
                  ),
                ),
              ),
            AppSurface(
              padding: EdgeInsets.zero,
              child: Column(
                children: items.asMap().entries.map((entry) {
                  final item = entry.value;
                  return AnimatedContainer(
                    duration: AppDesign.normal,
                    curve: Curves.easeOut,
                    decoration: BoxDecoration(
                      color: item.checked ? AppDesign.surfaceSoft.withValues(alpha: .55) : Colors.transparent,
                      borderRadius: BorderRadius.circular(AppDesign.radiusXl),
                    ),
                    child: ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      leading: Checkbox(
                        value: item.checked,
                        onChanged: (value) {
                          if (value != null) onToggle(item, value);
                        },
                      ),
                      title: AnimatedDefaultTextStyle(
                        duration: AppDesign.fast,
                        style: Theme.of(context).textTheme.bodyLarge!.copyWith(
                              fontWeight: item.checked ? FontWeight.w500 : FontWeight.w600,
                              color: item.checked ? AppDesign.secondaryText : AppDesign.text,
                              decoration: item.checked ? TextDecoration.lineThrough : null,
                            ),
                        child: Text(itemLabel(item)),
                      ),
                      subtitle: item.source == 'manual'
                          ? Text('Manuell hinzugefügt', style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: AppDesign.secondaryText, fontSize: 12))
                          : null,
                      // Artikel werden nur über das Drei-Punkte-Menü bearbeitet.
                      onTap: null,
                      trailing: PopupMenuButton<String>(
                        tooltip: 'Artikelaktionen',
                        onSelected: (value) {
                          if (value == 'edit') onEdit(item);
                          if (value == 'delete') onDelete(item);
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 'edit', child: Text('Bearbeiten')),
                          PopupMenuItem(value: 'delete', child: Text('Löschen')),
                        ],
                      ),
                    ),
                  );
                }).toList(),
              ),
            ),
          ],
        ),
      );
}

class _ShoppingEditResult {
  final String name;
  final num quantity;
  final String unit;
  const _ShoppingEditResult({required this.name, required this.quantity, required this.unit});
}

class _ShoppingItemDialog extends StatefulWidget {
  final ShoppingItem? item;
  const _ShoppingItemDialog({this.item});

  @override
  State<_ShoppingItemDialog> createState() => _ShoppingItemDialogState();
}

class _ShoppingItemDialogState extends State<_ShoppingItemDialog> {
  late final TextEditingController nameController;
  late final TextEditingController quantityController;
  late final TextEditingController unitController;

  @override
  void initState() {
    super.initState();
    final item = widget.item;
    nameController = TextEditingController(text: item?.name ?? '');
    quantityController = TextEditingController(text: item == null ? '' : (item.quantity % 1 == 0 ? item.quantity.toInt().toString() : item.quantity.toString()));
    unitController = TextEditingController(text: item?.unit ?? '');
  }

  @override
  void dispose() {
    nameController.dispose();
    quantityController.dispose();
    unitController.dispose();
    super.dispose();
  }

  void submit() {
    final name = nameController.text.trim();
    if (name.isEmpty) return;
    final parsed = num.tryParse(quantityController.text.trim().replaceAll(',', '.'));
    final quantity = parsed == null || parsed <= 0 ? 1 : parsed;
    Navigator.pop(context, _ShoppingEditResult(name: name, quantity: quantity, unit: unitController.text.trim()));
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.item != null;
    return AlertDialog(
      title: Text(editing ? 'Artikel bearbeiten' : 'Artikel hinzufügen'),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: nameController, autofocus: true, textCapitalization: TextCapitalization.sentences, decoration: const InputDecoration(labelText: 'Artikel', hintText: 'z. B. Parmesan')), 
          const SizedBox(height: 12),
          Row(children: [
            Expanded(child: TextField(controller: quantityController, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Menge', hintText: 'optional'))),
            const SizedBox(width: 12),
            Expanded(child: TextField(controller: unitController, textCapitalization: TextCapitalization.sentences, decoration: const InputDecoration(labelText: 'Einheit', hintText: 'z. B. g'))),
          ]),
          const SizedBox(height: 8),
          const Align(alignment: Alignment.centerLeft, child: Text('Menge und Einheit sind optional.')),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Abbrechen')),
        FilledButton(onPressed: submit, child: Text(editing ? 'Speichern' : 'Hinzufügen')),
      ],
    );
  }
}
