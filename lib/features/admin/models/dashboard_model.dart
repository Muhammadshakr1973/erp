class DashboardModel {
  final double monthlySales;
  final double monthlyProfit;
  final double totalReceivables;
  final double totalCustomerDebts;
  final double totalPayables;
  final double monthlyCollected;
  final double deliveredToOffice;
  final double lastMonthSales;
  final double lastMonthProfit;
  final double driversRemainingCash;
  final double lastCollectionAmount;
  final String? lastCollectionDriver;
  final List<TodaySalesmanPlanItem> todaySalesmenPlan;
  final List<LowMarginSpecialPriceAlert> lowMarginSpecialPriceAlerts;
  final YearlyUsersPerformance? yearlyUsersPerformance;

  DashboardModel({
    required this.monthlySales,
    required this.monthlyProfit,
    required this.totalReceivables,
    required this.totalCustomerDebts,
    required this.totalPayables,
    required this.monthlyCollected,
    required this.deliveredToOffice,
    required this.lastMonthSales,
    required this.lastMonthProfit,
    required this.driversRemainingCash,
    required this.lastCollectionAmount,
    this.lastCollectionDriver,
    this.todaySalesmenPlan = const [],
    this.lowMarginSpecialPriceAlerts = const [],
    this.yearlyUsersPerformance,
  });

  factory DashboardModel.fromJson(Map<String, dynamic> json) {
    final rawPlan = json['today_salesmen_plan'] as List? ?? [];
    final parsedPlan = rawPlan
        .map((item) => TodaySalesmanPlanItem.fromJson(Map<String, dynamic>.from(item)))
        .toList();

    final rawAlerts = json['low_margin_special_price_alerts'] as List? ?? [];
    final parsedAlerts = rawAlerts
        .map((item) => LowMarginSpecialPriceAlert.fromJson(Map<String, dynamic>.from(item)))
        .toList();

    final rawYearly = json['yearly_users_performance'];
    final parsedYearly = rawYearly is Map
        ? YearlyUsersPerformance.fromJson(Map<String, dynamic>.from(rawYearly))
        : null;

    return DashboardModel(
      monthlySales:
          double.tryParse(json['monthly_sales']?.toString() ?? '0') ?? 0.0,
      monthlyProfit:
          double.tryParse(json['monthly_profit']?.toString() ?? '0') ?? 0.0,
      totalReceivables:
          double.tryParse(json['total_receivables']?.toString() ?? '0') ?? 0.0,
      totalCustomerDebts:
          double.tryParse(json['total_customer_debts']?.toString() ?? json['total_receivables']?.toString() ?? '0') ?? 0.0,
      totalPayables:
          double.tryParse(json['total_payables']?.toString() ?? '0') ?? 0.0,
      monthlyCollected:
          double.tryParse(json['monthly_collected']?.toString() ?? '0') ?? 0.0,
      deliveredToOffice:
          double.tryParse(json['delivered_to_office']?.toString() ?? '0') ?? 0.0,
      lastMonthSales:
          double.tryParse(json['last_month_sales']?.toString() ?? '0') ?? 0.0,
      lastMonthProfit:
          double.tryParse(json['last_month_profit']?.toString() ?? '0') ?? 0.0,
      driversRemainingCash:
          double.tryParse(json['drivers_remaining_cash']?.toString() ?? '0') ?? 0.0,
      lastCollectionAmount:
          double.tryParse(json['last_collection_amount']?.toString() ?? '0') ?? 0.0,
      lastCollectionDriver: json['last_collection_driver']?.toString(),
      todaySalesmenPlan: parsedPlan,
      lowMarginSpecialPriceAlerts: parsedAlerts,
      yearlyUsersPerformance: parsedYearly,
    );
  }

  DashboardModel copyWith({
    double? monthlySales,
    double? monthlyProfit,
    double? totalReceivables,
    double? totalCustomerDebts,
    double? totalPayables,
    double? monthlyCollected,
    double? deliveredToOffice,
    double? lastMonthSales,
    double? lastMonthProfit,
    double? driversRemainingCash,
    double? lastCollectionAmount,
    String? lastCollectionDriver,
    List<TodaySalesmanPlanItem>? todaySalesmenPlan,
    List<LowMarginSpecialPriceAlert>? lowMarginSpecialPriceAlerts,
    YearlyUsersPerformance? yearlyUsersPerformance,
  }) {
    return DashboardModel(
      monthlySales: monthlySales ?? this.monthlySales,
      monthlyProfit: monthlyProfit ?? this.monthlyProfit,
      totalReceivables: totalReceivables ?? this.totalReceivables,
      totalCustomerDebts: totalCustomerDebts ?? this.totalCustomerDebts,
      totalPayables: totalPayables ?? this.totalPayables,
      monthlyCollected: monthlyCollected ?? this.monthlyCollected,
      deliveredToOffice: deliveredToOffice ?? this.deliveredToOffice,
      lastMonthSales: lastMonthSales ?? this.lastMonthSales,
      lastMonthProfit: lastMonthProfit ?? this.lastMonthProfit,
      driversRemainingCash: driversRemainingCash ?? this.driversRemainingCash,
      lastCollectionAmount: lastCollectionAmount ?? this.lastCollectionAmount,
      lastCollectionDriver: lastCollectionDriver ?? this.lastCollectionDriver,
      todaySalesmenPlan: todaySalesmenPlan ?? this.todaySalesmenPlan,
      lowMarginSpecialPriceAlerts: lowMarginSpecialPriceAlerts ?? this.lowMarginSpecialPriceAlerts,
      yearlyUsersPerformance: yearlyUsersPerformance ?? this.yearlyUsersPerformance,
    );
  }
}

class TodaySalesmanPlanItem {
  final int salesmanId;
  final String salesmanName;
  final String? salesmanPhone;
  final int routeId;
  final String routeName;
  final String? routeColor;
  final int customersCount;

  TodaySalesmanPlanItem({
    required this.salesmanId,
    required this.salesmanName,
    this.salesmanPhone,
    required this.routeId,
    required this.routeName,
    this.routeColor,
    required this.customersCount,
  });

  factory TodaySalesmanPlanItem.fromJson(Map<String, dynamic> json) {
    return TodaySalesmanPlanItem(
      salesmanId: (json['salesman_id'] is num)
          ? (json['salesman_id'] as num).toInt()
          : (int.tryParse(json['salesman_id']?.toString() ?? '0') ?? 0),
      salesmanName: json['salesman_name']?.toString() ?? '',
      salesmanPhone: json['salesman_phone']?.toString(),
      routeId: (json['route_id'] is num)
          ? (json['route_id'] as num).toInt()
          : (int.tryParse(json['route_id']?.toString() ?? '0') ?? 0),
      routeName: json['route_name']?.toString() ?? '',
      routeColor: json['route_color']?.toString(),
      customersCount: (json['customers_count'] is num)
          ? (json['customers_count'] as num).toInt()
          : (int.tryParse(json['customers_count']?.toString() ?? '0') ?? 0),
    );
  }
}

class LowMarginSpecialPriceAlert {
  final int id;
  final int orderId;
  final String orderNumber;
  final String? orderDate;
  final String orderStatus;
  final int salesmanId;
  final String salesmanName;
  final bool isCashVan;
  final int customerId;
  final String customerName;
  final int productId;
  final String productName;
  final int unitPrice;
  final int costPrice;
  final int profitMargin;

  LowMarginSpecialPriceAlert({
    required this.id,
    required this.orderId,
    required this.orderNumber,
    this.orderDate,
    required this.orderStatus,
    required this.salesmanId,
    required this.salesmanName,
    required this.isCashVan,
    required this.customerId,
    required this.customerName,
    required this.productId,
    required this.productName,
    required this.unitPrice,
    required this.costPrice,
    required this.profitMargin,
  });

  factory LowMarginSpecialPriceAlert.fromJson(Map<String, dynamic> json) {
    int parseInt(dynamic v) =>
        (v is num) ? v.toInt() : (int.tryParse(v?.toString() ?? '0') ?? 0);

    return LowMarginSpecialPriceAlert(
      id: parseInt(json['id']),
      orderId: parseInt(json['order_id']),
      orderNumber: json['order_number']?.toString() ?? '',
      orderDate: json['order_date']?.toString(),
      orderStatus: json['order_status']?.toString() ?? '',
      salesmanId: parseInt(json['salesman_id']),
      salesmanName: json['salesman_name']?.toString() ?? 'نادیار',
      isCashVan: json['is_cash_van'] == true || json['is_cash_van'] == 1,
      customerId: parseInt(json['customer_id']),
      customerName: json['customer_name']?.toString() ?? 'کڕیار',
      productId: parseInt(json['product_id']),
      productName: json['product_name']?.toString() ?? 'کاڵا',
      unitPrice: parseInt(json['unit_price']),
      costPrice: parseInt(json['cost_price']),
      profitMargin: parseInt(json['profit_margin']),
    );
  }
}

class YearlyUsersPerformance {
  final int currentYear;
  final int lastYear;
  final String periodStartThisYear;
  final String periodEndThisYear;
  final String periodStartLastYear;
  final String periodEndLastYear;
  final YearlyOverallSummary overall;
  final List<YearlyUserPerformanceItem> users;

  const YearlyUsersPerformance({
    required this.currentYear,
    required this.lastYear,
    required this.periodStartThisYear,
    required this.periodEndThisYear,
    required this.periodStartLastYear,
    required this.periodEndLastYear,
    required this.overall,
    this.users = const [],
  });

  factory YearlyUsersPerformance.fromJson(Map<String, dynamic> json) {
    int parseInt(dynamic v) =>
        (v is num) ? v.toInt() : (int.tryParse(v?.toString() ?? '0') ?? 0);

    final rawOverall = json['overall'];
    final rawUsers = json['users'] as List? ?? [];

    return YearlyUsersPerformance(
      currentYear: parseInt(json['current_year']),
      lastYear: parseInt(json['last_year']),
      periodStartThisYear: json['period_start_this_year']?.toString() ?? '',
      periodEndThisYear: json['period_end_this_year']?.toString() ?? '',
      periodStartLastYear: json['period_start_last_year']?.toString() ?? '',
      periodEndLastYear: json['period_end_last_year']?.toString() ?? '',
      overall: rawOverall is Map
          ? YearlyOverallSummary.fromJson(Map<String, dynamic>.from(rawOverall))
          : const YearlyOverallSummary(),
      users: rawUsers
          .whereType<Map>()
          .map((e) => YearlyUserPerformanceItem.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
    );
  }
}

class YearlyOverallSummary {
  final int totalUnitsThisYear;
  final int totalUnitsLastYear;
  final int totalProfitThisYear;
  final int totalProfitLastYear;
  final int totalOrdersThisYear;
  final int totalOrdersLastYear;
  final int totalPackedItemsThisYear;
  final int totalPackedItemsLastYear;
  final int totalDeliveredInvoicesThisYear;
  final int totalDeliveredInvoicesLastYear;

  const YearlyOverallSummary({
    this.totalUnitsThisYear = 0,
    this.totalUnitsLastYear = 0,
    this.totalProfitThisYear = 0,
    this.totalProfitLastYear = 0,
    this.totalOrdersThisYear = 0,
    this.totalOrdersLastYear = 0,
    this.totalPackedItemsThisYear = 0,
    this.totalPackedItemsLastYear = 0,
    this.totalDeliveredInvoicesThisYear = 0,
    this.totalDeliveredInvoicesLastYear = 0,
  });

  factory YearlyOverallSummary.fromJson(Map<String, dynamic> json) {
    int parseInt(dynamic v) =>
        (v is num) ? v.toInt() : (int.tryParse(v?.toString() ?? '0') ?? 0);

    return YearlyOverallSummary(
      totalUnitsThisYear: parseInt(json['total_units_this_year']),
      totalUnitsLastYear: parseInt(json['total_units_last_year']),
      totalProfitThisYear: parseInt(json['total_profit_this_year']),
      totalProfitLastYear: parseInt(json['total_profit_last_year']),
      totalOrdersThisYear: parseInt(json['total_orders_this_year']),
      totalOrdersLastYear: parseInt(json['total_orders_last_year']),
      totalPackedItemsThisYear: parseInt(json['total_packed_items_this_year']),
      totalPackedItemsLastYear: parseInt(json['total_packed_items_last_year']),
      totalDeliveredInvoicesThisYear: parseInt(json['total_delivered_invoices_this_year']),
      totalDeliveredInvoicesLastYear: parseInt(json['total_delivered_invoices_last_year']),
    );
  }
}

class YearlyUserPerformanceItem {
  final int userId;
  final String name;
  final String role;
  final String metricType;
  final String metricLabel;
  final String unitLabel;
  final int thisYearValue;
  final int lastYearValue;
  final int secondaryThisYear;
  final int secondaryLastYear;
  final int ordersThisYear;
  final int ordersLastYear;

  const YearlyUserPerformanceItem({
    required this.userId,
    required this.name,
    required this.role,
    required this.metricType,
    required this.metricLabel,
    required this.unitLabel,
    required this.thisYearValue,
    required this.lastYearValue,
    this.secondaryThisYear = 0,
    this.secondaryLastYear = 0,
    this.ordersThisYear = 0,
    this.ordersLastYear = 0,
  });

  factory YearlyUserPerformanceItem.fromJson(Map<String, dynamic> json) {
    int parseInt(dynamic v) =>
        (v is num) ? v.toInt() : (int.tryParse(v?.toString() ?? '0') ?? 0);

    return YearlyUserPerformanceItem(
      userId: parseInt(json['user_id']),
      name: json['name']?.toString() ?? '',
      role: json['role']?.toString() ?? '',
      metricType: json['metric_type']?.toString() ?? '',
      metricLabel: json['metric_label']?.toString() ?? '',
      unitLabel: json['unit_label']?.toString() ?? '',
      thisYearValue: parseInt(json['this_year_value']),
      lastYearValue: parseInt(json['last_year_value']),
      secondaryThisYear: parseInt(json['secondary_this_year']),
      secondaryLastYear: parseInt(json['secondary_last_year']),
      ordersThisYear: parseInt(json['orders_this_year']),
      ordersLastYear: parseInt(json['orders_last_year']),
    );
  }
}
