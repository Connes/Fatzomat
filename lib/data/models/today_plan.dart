import 'dart:convert';

class TodayPlan {
  final String id;
  final String? recipeId;
  final String decisionType;
  final String? decisionValue;
  final String status;
  final int servings;
  final String name;
  final String? description;
  final String? imageUrl;
  final String? imagePath;
  final bool isShared;
  final bool isSharedAccepted;
  final DateTime? shoppingListCompletedAt;

  const TodayPlan({
    required this.id,
    this.recipeId,
    this.decisionType = 'recipe',
    this.decisionValue,
    required this.status,
    required this.servings,
    required this.name,
    this.description,
    this.imageUrl,
    this.imagePath,
    this.isShared = false,
    this.isSharedAccepted = false,
    this.shoppingListCompletedAt,
  });

  bool get isRecipe => decisionType == 'recipe' && recipeId != null;

  /// Optional starter/dessert selections stored alongside the main recipe plan.
  List<Map<String, dynamic>> get menuCourses {
    final raw = decisionValue?.trim() ?? '';
    if (raw.isEmpty || !raw.startsWith('{')) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map || decoded['type'] != 'fatzomat_menu') return const [];
      final courses = decoded['courses'];
      if (courses is! List) return const [];
      return courses
          .whereType<Map>()
          .map((course) {
            final item = Map<String, dynamic>.from(course);
            item['cooked'] = isMenuRecipeCooked(item['recipe_id']?.toString() ?? '');
            item['selected'] = item['selected'] != false;
            return item;
          })
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  bool get mainShoppingSelected {
    final raw = decisionValue?.trim() ?? '';
    if (raw.isEmpty || !raw.startsWith('{')) return true;
    try {
      final decoded = jsonDecode(raw);
      return decoded is! Map || decoded['main_selected'] != false;
    } catch (_) {
      return true;
    }
  }

  bool isMenuRecipeCooked(String recipeId) {
    final raw = decisionValue?.trim() ?? '';
    if (raw.isEmpty || !raw.startsWith('{')) return false;
    try {
      final decoded = jsonDecode(raw);
      final cooked = decoded is Map ? decoded['cooked_recipe_ids'] : null;
      return cooked is List && cooked.any((id) => id.toString() == recipeId);
    } catch (_) {
      return false;
    }
  }

  bool isMenuCourseSelected(Map<String, dynamic> course) =>
      course['selected'] != false;

  Map<String, dynamic> get restaurantData {
    if (decisionType != 'dine_out' || decisionValue == null) return const <String, dynamic>{};
    try {
      final decoded = jsonDecode(decisionValue!);
      if (decoded is! Map) return const <String, dynamic>{};
      final payload = Map<String, dynamic>.from(decoded);
      // Imported ChatGPT suggestions use a versioned envelope. Older dine-out
      // decisions store restaurant fields directly, so keep supporting both.
      final nestedRestaurant = payload['restaurant'];
      if (nestedRestaurant is Map) {
        return Map<String, dynamic>.from(nestedRestaurant);
      }
      return payload;
    } catch (_) {
      return const <String, dynamic>{};
    }
  }

  String get restaurantName =>
      restaurantData['name']?.toString().trim().isNotEmpty == true
          ? restaurantData['name'].toString()
          : (decisionValue ?? 'Auswahl');

  String? get restaurantAddress => _nullable(restaurantData['address']);
  String? get restaurantCity => _nullable(restaurantData['city']);
  String? get restaurantPhone => _nullable(restaurantData['phone']);
  String? get restaurantWebsite => _nullable(restaurantData['website']);
  String? get restaurantOpeningHours => _nullable(restaurantData['opening_hours']);
  String? get restaurantCuisine => _nullable(restaurantData['cuisine']);
  bool get restaurantDeliveryAvailable => restaurantData['delivery_available'] == true;
  double? get restaurantDistanceKm => (restaurantData['distance_km'] as num?)?.toDouble();

  static String? _nullable(dynamic value) {
    final text = value?.toString().trim() ?? '';
    return text.isEmpty ? null : text;
  }

  String get displayTitle {
    if (isRecipe) return name;
    if (decisionType == 'order') return 'Wir bestellen · ${decisionValue ?? 'Auswahl'}';
    if (decisionType == 'dine_out') return 'Wir gehen essen · $restaurantName';
    if (decisionType == 'surprise') return 'Überrasch mich · ${decisionValue ?? 'Heute entscheidet der Zufall'}';
    return name;
  }

  factory TodayPlan.fromMap(Map<String, dynamic> map) {
    final recipe = map['recipes'] is Map
        ? Map<String, dynamic>.from(map['recipes'] as Map)
        : const <String, dynamic>{};
    final recipeId = map['recipe_id']?.toString();
    final decisionType = map['decision_type']?.toString() ?? 'recipe';
    return TodayPlan(
      id: map['id'].toString(),
      recipeId: recipeId?.isEmpty == true ? null : recipeId,
      decisionType: decisionType,
      decisionValue: map['decision_value']?.toString(),
      status: map['status']?.toString() ?? 'planned',
      servings: (map['servings'] as num?)?.toInt() ?? (recipe['servings'] as num?)?.toInt() ?? 2,
      name: recipe['name']?.toString() ?? 'Heute',
      description: recipe['description']?.toString(),
      imageUrl: recipe['image_url']?.toString(),
      imagePath: recipe['image_path']?.toString(),
      isShared: map['is_shared'] == true,
      isSharedAccepted: map['is_shared_accepted'] == true,
      shoppingListCompletedAt: map['shopping_list_completed_at'] == null
          ? null
          : DateTime.tryParse(map['shopping_list_completed_at'].toString()),
    );
  }
}
