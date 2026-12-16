import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart'
    show ReplacementMode;
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart'
    show SK2PurchaseDetails;
import 'package:in_app_purchase_storekit/store_kit_2_wrappers.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:purchases_flutter/purchases_flutter.dart' as rc;
import 'package:shared_preferences/shared_preferences.dart';

import '../api_keys.dart';
import 'annual_nudge_service.dart';
import 'gomarketme_service.dart';
import 'play_offers.dart';
import 'mixpanel_service.dart';
import 'review_access.dart';

/// Fallback when RevenueCat can't name a product. Deliberately NOT one of the
/// price-experiment SKUs, so a user who never got assigned a variant can't be
/// miscounted as a conversion for one.
const String kAnnualProductId = 'sneakscan_annual';

/// Free-trial length, in days, used only when RevenueCat can't say — the
/// fallback [kAnnualProductId]'s trial. Everywhere else the length comes from
/// the user's own offering via [SubscriptionService.trialDaysFor], so a trial
/// experiment needs no app change.
const int kTrialDays = 7;

/// A free trial's length in the unit the store sells it in: days (weeks are
/// whole days) or calendar months. Month trials run 28–31 days depending on
/// the start date, so the paywall never states one as a day count.
@immutable
class TrialLength {
  /// The number of [isMonths] months, or of days otherwise.
  final int count;
  final bool isMonths;

  const TrialLength.days(this.count) : isMonths = false;
  const TrialLength.months(this.count) : isMonths = true;

  /// From a store period. Null for an unknown unit or a non-positive count.
  static TrialLength? fromPeriod(rc.PeriodUnit unit, int count) {
    if (count <= 0) return null;
    return switch (unit) {
      rc.PeriodUnit.day => TrialLength.days(count),
      rc.PeriodUnit.week => TrialLength.days(count * 7),
      rc.PeriodUnit.month => TrialLength.months(count),
      rc.PeriodUnit.year => TrialLength.months(count * 12),
      rc.PeriodUnit.unknown => null,
    };
  }

  /// A day count for timing that doesn't reach the user. Months count as 30.
  int get approxDays => isMonths ? count * 30 : count;

  /// "7 day", "1 month", "3 month": reads as "7 day free trial".
  String get label => isMonths ? '$count month' : '$count day';

  @override
  bool operator ==(Object other) =>
      other is TrialLength &&
      other.count == count &&
      other.isMonths == isMonths;

  @override
  int get hashCode => Object.hash(count, isMonths);

  @override
  String toString() => 'TrialLength($label)';
}

/// Product-id prefixes for the plans. RevenueCat is the source of truth for
/// which SKUs exist and who gets which one — the experiment's ids are never
/// enumerated in the app. These prefixes are only a sanity check on what comes
/// back, so a mistyped or foreign product id can't reach the purchase flow.
/// Enumerating the variants instead is what once silently served $59.99 to
/// every arm outside the original three.
const String _annualPrefix = 'sneakscan_annual';
const String _monthlyPrefix = 'sneakscan_monthly';

/// Whether a product id RevenueCat handed us is one of our annual SKUs
/// (`sneakscan_annual`, `sneakscan_annual_ab_7999`, `sneakscan_annual_8999`…).
bool isAnnualVariantProductId(String id) => id.startsWith(_annualPrefix);

/// Whether a product id is one of our monthly SKUs (`sneakscan_monthly_1499`…).
/// There is no fallback monthly SKU: an offering without a monthly package
/// simply shows the annual plan alone.
bool isMonthlyVariantProductId(String id) => id.startsWith(_monthlyPrefix);

/// The plans a paywall can offer. Annual is always available (it has a
/// fallback SKU); monthly only when the assigned offering carries one.
enum SubscriptionPlan { annual, monthly }

enum SubscriptionStatus { loading, freeTrial, active, expired, cancelled }

class SubscriptionService extends ChangeNotifier {
  static final SubscriptionService instance = SubscriptionService._();
  SubscriptionService._();

  static const _storeKitChannel = MethodChannel('com.sneakerscanner/storekit');
  static const _androidIdChannel = MethodChannel(
    'com.sneakerscanner/androidid',
  );

  SubscriptionStatus _status = SubscriptionStatus.loading;

  /// Store products priced so far, keyed by id: the fallback SKU plus whichever
  /// variant RevenueCat assigned this session.
  ///
  /// Every offer is kept, not just the first. On Play a subscription comes back
  /// as one entry per offer, and which one we buy — and whether a free trial is
  /// among them — is the whole basis for trial eligibility.
  final Map<String, List<ProductDetails>> _products = {};

  // Price A/B test: RevenueCat picks which product this user is offered.
  String? _assignedProductId;

  /// The monthly product from the same assigned offering, when it has one.
  /// Assigned and frozen together with [_assignedProductId], so the two plan
  /// cards always come from the same experiment arm.
  String? _assignedMonthlyProductId;
  String? _assignedOfferingId;

  /// The offering object itself, not just its id. RevenueCat reads placement
  /// and targeting context off this when a paywall impression is reported, so
  /// the id alone isn't enough to tie a view to an experiment arm.
  rc.Offering? _assignedOffering;

  bool _offeringsResolved = false;
  Timer? _offeringsTimer;

  /// Completes when the A/B offering has resolved one way or the other, so a
  /// paywall can wait for experiment context before reporting its impression.
  Completer<void>? _offeringsCompleter;

  // An assignment that landed after the backstop timer already committed this
  // session to the fallback. Held rather than dropped, and applied as soon as
  // there's no paywall on screen for it to change the price of.
  String? _pendingAssignedProductId;
  String? _pendingAssignedMonthlyProductId;
  String? _pendingAssignedOfferingId;
  rc.Offering? _pendingAssignedOffering;

  /// Paywalls currently mounted. While this is non-zero the displayed price is
  /// frozen — a late variant would otherwise move the number a user is looking
  /// at, possibly mid-tap.
  int _paywallsOnScreen = 0;

  /// Product id the last `Paywall Variant Assigned` event reported, so a late
  /// assignment re-fires it but a repeat resolve doesn't.
  String? _trackedVariantProductId;

  /// Completes when the store product query has finished (or failed), so the
  /// variant tracking can report a real price and a real availability flag
  /// instead of racing the query it depends on.
  Completer<void>? _productsQueried;

  /// The subscription the store last reported as active, and the purchase
  /// behind it. Drives the monthly → annual upgrade offer; on Android the
  /// purchase itself is required to replace the old plan instead of stacking
  /// a second subscription on top of it.
  String? _activeProductId;
  PurchaseDetails? _activePurchase;

  /// The product of the most recent completed (non-restore) purchase, so a
  /// screen can tell that *its* purchase landed even when the user was
  /// already subscribed and the status never changes.
  String? _lastPurchasedProductId;

  bool _purchasePending = false;
  bool _purchaseCancelled = false;
  String? _purchaseError;
  bool _purchaseInitiated = false;
  bool _lastActivationWasRestore = false;
  bool _initialized = false;

  // null = unknown (not yet checked), true = eligible, false = not eligible
  bool? _isEligibleForTrial;

  // Launch check state — resolves once StoreKit confirms status on startup.
  bool _isLaunchCheck = false;
  Timer? _launchCheckTimer;
  Completer<void>? _launchCheckCompleter;

  StreamSubscription<List<PurchaseDetails>>? _purchaseSubscription;

  SubscriptionStatus get status => _status;
  bool get purchasePending => _purchasePending;
  bool get purchaseCancelled => _purchaseCancelled;
  String? get purchaseError => _purchaseError;

  /// Offers for the product this user should be shown — the RevenueCat-assigned
  /// A/B variant, falling back to the legacy SKU whenever RevenueCat didn't name
  /// one (offline, misconfigured dashboard, tracking disabled).
  List<ProductDetails> get _annualOffers =>
      _products[_assignedProductId ?? kAnnualProductId] ??
      _products[kAnnualProductId] ??
      const [];

  /// The exact offer to purchase.
  ///
  /// Chosen rather than taken in order: Play doesn't guarantee which offer comes
  /// back first, so buying `.first` is how a trial-eligible user gets charged
  /// immediately.
  ProductDetails? get annualProduct =>
      pickOffer(_annualOffers, wantTrial: _isEligibleForTrial == true);

  /// The renewal price, formatted. Reads past any trial or intro phase, so the
  /// paywall's price line can't render "Free".
  String? get annualPriceLabel => recurringPriceLabel(annualProduct);

  /// The monthly offer to purchase, or null when the assigned offering has no
  /// monthly package or the store didn't return it (e.g. still in review).
  ProductDetails? get monthlyProduct {
    final id = _assignedMonthlyProductId;
    if (id == null) return null;
    return pickOffer(
      _products[id] ?? const [],
      wantTrial: _isEligibleForTrial == true,
    );
  }

  String? get monthlyPriceLabel => recurringPriceLabel(monthlyProduct);

  /// True when the paywall should show annual and monthly plan cards. False
  /// means the single-plan annual paywall, exactly as before monthly existed.
  bool get hasMonthlyPlan => annualProduct != null && monthlyProduct != null;

  ProductDetails? productFor(SubscriptionPlan plan) =>
      plan == SubscriptionPlan.monthly ? monthlyProduct : annualProduct;

  String? get activeProductId => _activeProductId;

  String? get lastPurchasedProductId => _lastPurchasedProductId;

  /// Which plan the active subscription is on, or null when unknown (not
  /// subscribed, review access, or a product we don't recognise).
  SubscriptionPlan? get activePlan {
    final id = _activeProductId;
    if (id == null || !isSubscribed) return null;
    if (isMonthlyVariantProductId(id)) return SubscriptionPlan.monthly;
    if (isAnnualVariantProductId(id)) return SubscriptionPlan.annual;
    return null;
  }

  /// The monthly product the user is actually paying for — which may not be
  /// the one their current offering would sell them, if prices moved since.
  ProductDetails? get activeMonthlyProduct {
    if (activePlan != SubscriptionPlan.monthly) return null;
    return pickOffer(_products[_activeProductId] ?? const [], wantTrial: false);
  }

  /// The annual offer a monthly subscriber would switch to. Never a trial
  /// offer: they've already subscribed.
  ProductDetails? get upgradeAnnualProduct =>
      pickOffer(_annualOffers, wantTrial: false);

  /// Waits (briefly) for everything [canUpgradeToAnnual] needs — chiefly the
  /// price of the user's monthly plan, which loads after the launch check
  /// identifies it. Returns immediately when there's nothing to wait for.
  Future<void> awaitUpgradeReady({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (canUpgradeToAnnual || activePlan != SubscriptionPlan.monthly) return;
    final ready = Completer<void>();
    void check() {
      if (canUpgradeToAnnual && !ready.isCompleted) ready.complete();
    }

    addListener(check);
    try {
      await ready.future.timeout(timeout, onTimeout: () {});
    } finally {
      removeListener(check);
    }
  }

  /// When the active monthly plan was first *charged* — after any free
  /// trial. Null when not on monthly, still in the trial, or RevenueCat can't
  /// say (unconfigured, offline, or it hasn't seen the purchase yet); the
  /// caller then simply doesn't prompt, and tries again next time.
  ///
  /// Only RevenueCat has this: the store hands the app the latest renewal on
  /// iOS and the original purchase on Android, neither of which says when
  /// paying started.
  Future<DateTime?> monthlyFirstPaymentDate() async {
    final productId = _activeProductId;
    if (productId == null ||
        activePlan != SubscriptionPlan.monthly ||
        !_revenueCatConfigured) {
      return null;
    }
    final timing = AnnualNudgeService.timing;
    try {
      // RevenueCat caches customer info for up to 5 minutes — a whole sandbox
      // "month" — so sandbox timing always asks for fresh data.
      if (timing.isSandbox) await rc.Purchases.invalidateCustomerInfoCache();
      final info = await rc.Purchases.getCustomerInfo().timeout(
        const Duration(seconds: 5),
      );
      // Play keys are `productId:basePlanId`; App Store keys are bare.
      for (final entry in info.subscriptionsByProductIdentifier.entries) {
        if (entry.key.split(':').first != productId) continue;
        final sub = entry.value;
        final original = DateTime.tryParse(
          sub.originalPurchaseDate ?? sub.purchaseDate,
        )?.toLocal();
        final periodEnd = DateTime.tryParse(sub.expiresDate ?? '')?.toLocal();
        if (original == null || periodEnd == null) return null;
        return AnnualNudgeService.firstPaymentDate(
          originalPurchase: original,
          currentPeriodEnd: periodEnd,
          inTrial: sub.periodType == rc.PeriodType.trial,
          trialLength:
              timing.trialLength ??
              Duration(days: trialDaysFor(SubscriptionPlan.monthly)),
          timing: timing,
        );
      }
    } catch (e) {
      debugPrint('[RC] First payment lookup failed: $e');
    }
    return null;
  }

  /// True when the soft paywall should pitch switching to annual.
  bool get canUpgradeToAnnual =>
      !ReviewAccess.instance.isGranted &&
      activePlan == SubscriptionPlan.monthly &&
      activeMonthlyProduct != null &&
      upgradeAnnualProduct != null;

  /// False until RevenueCat has had its say. The paywall skeletons the price
  /// and blocks the subscribe button while this is false, so nobody can buy at
  /// a price that's about to change under them.
  bool get offeringsResolved => _offeringsResolved;
  String? get assignedProductId => _assignedProductId;
  String? get assignedOfferingId => _assignedOfferingId;

  /// The offering to report alongside a paywall impression. Null when this
  /// session fell back to the legacy SKU.
  rc.Offering? get assignedOffering => _assignedOffering;

  /// False when `Purchases.configure` never succeeded — there's no RevenueCat
  /// customer to attach anything to.
  bool get revenueCatConfigured => _revenueCatConfigured;

  /// True when RevenueCat named a variant the store returned no price for. The
  /// paywall then silently shows — and charges — the legacy price, so this is
  /// what separates "never enrolled" from "enrolled, but that SKU isn't live".
  bool get assignedProductMissingFromStore {
    final assigned = _assignedProductId;
    return assigned != null && (_products[assigned]?.isEmpty ?? true);
  }

  /// True only when the subscription is currently active (including trial period).
  ///
  /// Review access short-circuits both entitlement getters, which is the only
  /// place the bypass needs to exist: splash routing, the lapse kick-out in
  /// MainScreen and every scan gate all read through these two.
  ///
  /// The store's answer is only good until the period it covers ends: past an
  /// App Store plan's expiration date this is false until the store is asked
  /// again (see [periodEnded]), so a plan never outlives itself in memory.
  bool get canScan => ReviewAccess.instance.isGranted || _hasEntitlement;

  bool get isSubscribed => ReviewAccess.instance.isGranted || _hasEntitlement;

  bool get _hasEntitlement =>
      _status == SubscriptionStatus.active && !periodEnded;

  /// The plan last confirmed by the store has passed its expiration date, so
  /// only the store can say whether it renewed or lapsed: call
  /// [verifyEntitlement] before deciding anything. iOS only — Play doesn't
  /// give the app an expiry, so Android relies on [recheckIfStale].
  bool get periodEnded {
    final purchase = _activePurchase;
    return _status == SubscriptionStatus.active &&
        purchase != null &&
        _isExpiredTransaction(purchase);
  }

  /// Starts a background store check if the last answer is older than
  /// [_maxCheckAge]. Called at the scan gate so a plan that lapses while the
  /// app stays in the foreground is caught (a lapse found sends MainScreen to
  /// the paywall), without a store round trip in front of every scan.
  void recheckIfStale() {
    final last = _lastCheckedAt;
    if (last != null && DateTime.now().difference(last) < _maxCheckAge) return;
    recheckSubscription();
  }

  static const _maxCheckAge = Duration(minutes: 5);

  /// When the store last answered a subscription check.
  DateTime? _lastCheckedAt;
  bool get lastActivationWasRestore => _lastActivationWasRestore;

  bool get isLapsedSubscriber =>
      _status == SubscriptionStatus.expired ||
      _status == SubscriptionStatus.cancelled;

  /// Re-queries StoreKit/Play Billing for current status.
  /// Called when the app returns to the foreground.
  void recheckSubscription() {
    if (_isLaunchCheck) return; // Already checking
    if (_purchasePending || _purchaseInitiated) {
      return; // Purchase in flight — let it resolve naturally
    }
    _startLaunchCheck();
  }

  /// Asks the store again and waits for the answer, for routing decisions that
  /// must not rest on a status cached earlier in the session — e.g. right after
  /// sign-in, where an account signed out of and back into can have lapsed in
  /// between. Waits past the check's own 4 s fallback, so the result is always
  /// a fresh one rather than whatever was cached when the wait gave up.
  Future<void> verifyEntitlement() async {
    await initialize();
    // A check already under way (e.g. the launch check) answers the question.
    if (!_isLaunchCheck) {
      if (_purchasePending || _purchaseInitiated) return;
      _startLaunchCheck();
    }
    final completer = _launchCheckCompleter;
    if (completer == null || completer.isCompleted) return;
    await completer.future.timeout(
      const Duration(seconds: 6),
      onTimeout: () {},
    );
  }

  /// True for an App Store subscription transaction whose period has already
  /// ended. StoreKit's current entitlements should never include one, but its
  /// local cache can lag behind a lapse (notably in sandbox), and a lapsed
  /// plan must never unlock the app.
  static bool _isExpiredTransaction(PurchaseDetails p) {
    if (p is! SK2PurchaseDetails) return false;
    final ms = int.tryParse(p.expirationDate ?? '');
    if (ms == null) return false;
    return DateTime.fromMillisecondsSinceEpoch(ms).isBefore(DateTime.now());
  }

  // RevenueCat observer-mode tracking (purchases completed by this app).
  // Purchase flow and entitlements stay on in_app_purchase; RevenueCat only
  // receives purchase events for analytics.
  static bool _revenueCatConfigured = false;
  static const _rcBackfillPrefsKey = 'rc_purchases_backfilled_v1';

  /// Safe to call multiple times — subsequent calls are no-ops.
  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;

    // Created before the RevenueCat call below so the variant tracking always
    // has something to await, whichever of the two finishes first.
    _productsQueried = Completer<void>();
    _offeringsCompleter = Completer<void>();

    // Never awaited, so a slow RevenueCat SDK can't delay or block the purchase
    // flow. The product query below runs in parallel with it, so the paywall
    // waits on the slower of the two rather than their sum.
    unawaited(_configureRevenueCat());

    // Backstop on the A/B variant lookup. The subscribe button is disabled
    // until offerings resolve, and RevenueCat's own timeouts add up to far
    // longer than anyone should stare at a dead hard paywall. Resolving early
    // just means falling back to kAnnualProductId.
    _offeringsTimer?.cancel();
    _offeringsTimer = Timer(const Duration(seconds: 6), () {
      if (!_offeringsResolved) {
        debugPrint('[RC] Offerings timed out — using fallback product');
        _resolveOfferings();
      }
    });

    // Detect lapsed subscribers to show the correct button label.
    // iOS: query StoreKit intro offer eligibility (from Apple).
    // Android: resolved from Play's own offer list once products load below —
    // see _resolveAndroidTrialEligibility.
    if (Platform.isIOS) {
      _checkTrialEligibility().then((eligible) {
        _isEligibleForTrial = eligible;
        if (!eligible && _status == SubscriptionStatus.loading) {
          _status = SubscriptionStatus.cancelled;
          notifyListeners();
        }
      });
    } else if (!Platform.isAndroid) {
      _isEligibleForTrial = true;
    }

    // Set up purchase stream listener FIRST.
    _purchaseSubscription?.cancel();
    _purchaseSubscription = InAppPurchase.instance.purchaseStream.listen(
      _onPurchaseUpdate,
      onError: (error) {
        _purchaseError = error.toString();
        _completeLaunchCheck(SubscriptionStatus.freeTrial);
        notifyListeners();
      },
    );

    // Load IAP products. Capped so a stalled store query can't prevent the
    // launch check below from ever starting — that would leave status stuck on
    // `loading` and spin the paywall button forever.
    // Only the fallback SKU is known up front — RevenueCat names the variant,
    // and _loadOfferings prices it the moment it does. This guarantees a price
    // exists even if RevenueCat never answers.
    try {
      await _loadProducts({
        kAnnualProductId,
      }).timeout(const Duration(seconds: 10));
    } catch (e) {
      debugPrint('[IAP] Product load failed or timed out: $e');
    } finally {
      if (!(_productsQueried?.isCompleted ?? true)) {
        _productsQueried!.complete();
      }
    }

    // Deliberately before _startLaunchCheck: resolving eligibility here rather
    // than from an unawaited future means the 4 s launch-check timer can never
    // fire while it's still unknown, which is what used to let the trial
    // paywall show to an account that had already used its trial.
    _resolveAndroidTrialEligibility();

    // Silently query StoreKit/Play Billing for current subscription status.
    // Results arrive via the purchase stream. _startLaunchCheck is non-blocking;
    // call awaitLaunchCheck() to wait for resolution.
    _startLaunchCheck();
  }

  Future<void> _configureRevenueCat() async {
    if (_revenueCatConfigured) {
      // Configuration is static and survives reset(), but the offerings state
      // does not — re-resolve it or a re-initialize (e.g. after deleteAccount)
      // would leave the paywall skeleton up and its button dead forever.
      await _loadOfferings();
      return;
    }
    final apiKey = Platform.isIOS
        ? ApiKeys.revenueCatAppleApiKey
        : Platform.isAndroid
        ? ApiKeys.revenueCatGoogleApiKey
        : '';
    if (apiKey.isEmpty) {
      debugPrint('[RC] No API key for this platform — tracking disabled');
      _resolveOfferings();
      return;
    }
    try {
      final configuration = rc.PurchasesConfiguration(apiKey)
        ..purchasesAreCompletedBy = rc.PurchasesAreCompletedByMyApp(
          storeKitVersion: rc.StoreKitVersion.storeKit2,
        );
      await rc.Purchases.configure(
        configuration,
      ).timeout(const Duration(seconds: 15));
      _revenueCatConfigured = true;
      debugPrint('[RC] Configured (observer mode)');
      _backfillRevenueCatPurchases();
      await _loadOfferings();
    } catch (e) {
      debugPrint('[RC] Configure failed — tracking disabled: $e');
      _resolveOfferings();
    }
  }

  /// Prints the RevenueCat customer id — the one to search for under
  /// Customers in the dashboard, e.g. to override this device's offering while
  /// testing — with the offering it was served. Shows in the `flutter run`
  /// terminal and Xcode's console alike. Debug builds only.
  Future<void> _logCustomerId(String? offeringId) async {
    if (!kDebugMode) return;
    try {
      final id = await rc.Purchases.appUserID;
      debugPrint(
        '\n==================== RevenueCat ====================\n'
        '[RC] Customer ID: $id\n'
        '[RC] Offering:    ${offeringId ?? "<none>"}\n'
        '====================================================',
      );
    } catch (e) {
      debugPrint('[RC] Could not read customer ID: $e');
    }
  }

  /// Resolves the price A/B variant from RevenueCat's current offering.
  ///
  /// RevenueCat assigns the experiment variant server-side; all we do is honor
  /// whichever offering it hands back. Any failure leaves [_assignedProductId]
  /// null, which falls the paywall back to [kAnnualProductId].
  Future<void> _loadOfferings() async {
    try {
      // Comfortably longer than the 6 s UI backstop. The two used to be equal,
      // which meant a cold start slow enough to matter lost the race every
      // time; a late answer is no longer thrown away, so the extra headroom
      // costs nothing but buys the variant back on slow networks.
      final offerings = await rc.Purchases.getOfferings().timeout(
        const Duration(seconds: 12),
      );
      final current = offerings.current;
      await _logCustomerId(current?.identifier);

      // The single most useful line when the experiment looks dead: it says
      // whether RevenueCat enrolled this customer at all (a variant offering
      // id rather than the default one) before any of our own logic runs.
      debugPrint(
        '[RC] Offerings: current="${current?.identifier ?? "<none>"}" '
        'packages=${current?.availablePackages.length ?? 0} '
        'all=${offerings.all.keys.toList()}',
      );

      if (current == null) {
        debugPrint('[RC] No current offering — using fallback product');
        return;
      }
      // `annual` covers the standard $rc_annual package; fall back to the first
      // package that isn't monthly, so a custom package identifier still works
      // without the monthly package being mistaken for the annual one.
      final package = _annualPackageOf(current);
      final rawId = package?.storeProduct.identifier;
      if (rawId == null) {
        // The offering exists but carries no buyable package — almost always
        // its products failed to load from the store (not approved, wrong
        // bundle id, missing Play base plan) rather than anything RevenueCat
        // did wrong. Naming the offering makes that distinction visible.
        debugPrint(
          '[RC] Offering "${current.identifier}" has no available packages — '
          'its products are missing from the store; using fallback',
        );
        return;
      }
      // Play returns subscriptions as `productId:basePlanId`; the store query
      // and purchase flow both key off the bare product id.
      final productId = rawId.split(':').first;
      if (!isAnnualVariantProductId(productId)) {
        // A dashboard typo would otherwise leave `annualProduct` null and dead
        // -button the paywall. Fall back rather than ship a broken purchase.
        debugPrint(
          '[RC] Offering "${current.identifier}" names foreign product '
          '"$productId" — ignored',
        );
        return;
      }
      // Optional second plan. `monthly` covers the standard $rc_monthly
      // package; otherwise any package whose product looks monthly.
      final monthlyPackage = _monthlyPackageOf(current);
      final monthlyRawId = monthlyPackage == null
          ? null
          : _bareProductId(monthlyPackage);
      final monthlyId =
          monthlyRawId != null && isMonthlyVariantProductId(monthlyRawId)
          ? monthlyRawId
          : null;
      if (monthlyRawId != null && monthlyId == null) {
        debugPrint(
          '[RC] Offering "${current.identifier}" names foreign monthly product '
          '"$monthlyRawId" — ignored',
        );
      }
      // The app never guesses which SKUs the experiment uses, so this is the
      // first moment the assigned ones are known — price them now, or the
      // paywall would fall back to the legacy price with no way to recover.
      try {
        await _loadProducts({
          productId,
          ?monthlyId,
        }).timeout(const Duration(seconds: 8));
      } catch (e) {
        debugPrint('[IAP] Query for assigned variant $productId failed: $e');
      }
      // The variants share a subscription group, so this should agree with the
      // fallback SKU's answer — recomputed anyway so a future regrouping can't
      // silently leave the wrong variant on screen.
      _resolveAndroidTrialEligibility();
      if (_offeringsResolved) {
        // The backstop timer already committed this session to the fallback.
        // Hold the assignment rather than drop it: applying it now could move
        // the price under a live subscribe button, but applying it the moment
        // no paywall is on screen cannot.
        _pendingAssignedProductId = productId;
        _pendingAssignedMonthlyProductId = monthlyId;
        _pendingAssignedOfferingId = current.identifier;
        _pendingAssignedOffering = current;
        debugPrint(
          '[RC] Offerings arrived after timeout — holding $productId until '
          'no paywall is on screen',
        );
        _applyPendingAssignment();
        return;
      }
      _assignedProductId = productId;
      _assignedMonthlyProductId = monthlyId;
      _assignedOfferingId = current.identifier;
      _assignedOffering = current;
      debugPrint(
        '[RC] Assigned $productId'
        '${monthlyId != null ? ' + $monthlyId' : ''} '
        'from offering $_assignedOfferingId',
      );
    } catch (e) {
      debugPrint('[RC] Offerings fetch failed — using fallback product: $e');
      // Still worth knowing who this is when offerings never arrived.
      await _logCustomerId(null);
    } finally {
      _resolveOfferings();
    }
  }

  /// Play returns subscriptions as `productId:basePlanId`; the store query
  /// and purchase flow both key off the bare product id.
  static String _bareProductId(rc.Package p) =>
      p.storeProduct.identifier.split(':').first;

  /// The offering's annual package: the standard `$rc_annual` one, else the
  /// first package that isn't monthly, so a custom package identifier still
  /// works without the monthly package being mistaken for the annual one.
  static rc.Package? _annualPackageOf(rc.Offering offering) =>
      offering.annual ??
      offering.availablePackages
          .where((p) => !isMonthlyVariantProductId(_bareProductId(p)))
          .firstOrNull;

  /// The offering's monthly package, if it has one.
  static rc.Package? _monthlyPackageOf(rc.Offering offering) =>
      offering.monthly ??
      offering.availablePackages
          .where((p) => isMonthlyVariantProductId(_bareProductId(p)))
          .firstOrNull;

  /// Free-trial length of [plan] in this user's offering, in days, as the
  /// store reports it through RevenueCat. A trial-length experiment is just a
  /// different offering, so every piece of trial copy follows it with no app
  /// change. [kTrialDays] only when RevenueCat hasn't assigned an offering
  /// (the fallback product) or the product reports no free trial.
  ///
  /// A month-long trial comes back as 30 here, which is only an estimate:
  /// anything shown to the user should use [trialLengthFor] instead.
  int trialDaysFor(SubscriptionPlan plan) => trialLengthFor(plan).approxDays;

  /// Free-trial length of [plan] in this user's offering, in the unit the
  /// store reports it in. Month trials stay in months because the stores bill
  /// them by calendar month (28–31 days), so no single day count is right.
  TrialLength trialLengthFor(SubscriptionPlan plan) {
    final offering = _assignedOffering;
    if (offering == null) return const TrialLength.days(kTrialDays);
    final package = plan == SubscriptionPlan.monthly
        ? _monthlyPackageOf(offering)
        : _annualPackageOf(offering);
    return freeTrialLength(package?.storeProduct) ??
        const TrialLength.days(kTrialDays);
  }

  /// Length of [product]'s free trial in days, or null if it has none. Month
  /// trials are estimated at 30 days; see [freeTrialLength].
  @visibleForTesting
  static int? freeTrialDays(rc.StoreProduct? product) =>
      freeTrialLength(product)?.approxDays;

  /// Length of [product]'s free trial, or null if it has none.
  ///
  /// Play: the free phase of a subscription option (the default one first —
  /// the offer RevenueCat would buy). App Store: the introductory offer, when
  /// it's free.
  @visibleForTesting
  static TrialLength? freeTrialLength(rc.StoreProduct? product) {
    if (product == null) return null;
    for (final option in [
      ?product.defaultOption,
      ...?product.subscriptionOptions,
    ]) {
      final period = option.freePhase?.billingPeriod;
      if (period == null) continue;
      final length = TrialLength.fromPeriod(period.unit, period.value);
      if (length != null) return length;
    }
    final intro = product.introductoryPrice;
    if (intro != null && intro.price == 0) {
      return TrialLength.fromPeriod(
        intro.periodUnit,
        intro.periodNumberOfUnits * (intro.cycles < 1 ? 1 : intro.cycles),
      );
    }
    return null;
  }

  /// Promotes a late assignment once it can't move a price a user is reading.
  void _applyPendingAssignment() {
    final productId = _pendingAssignedProductId;
    if (productId == null) return;
    if (_paywallsOnScreen > 0 || _purchaseInitiated || _purchasePending) return;
    _assignedProductId = productId;
    _assignedMonthlyProductId = _pendingAssignedMonthlyProductId;
    _assignedOfferingId = _pendingAssignedOfferingId;
    _assignedOffering = _pendingAssignedOffering;
    _pendingAssignedProductId = null;
    _pendingAssignedMonthlyProductId = null;
    _pendingAssignedOfferingId = null;
    _pendingAssignedOffering = null;
    debugPrint('[RC] Applied late assignment $productId');
    unawaited(_trackVariantAssigned());
    notifyListeners();
  }

  /// Paywall lifecycle, so a late variant can't change the price mid-view.
  void paywallShown() => _paywallsOnScreen++;

  void paywallDismissed() {
    if (_paywallsOnScreen > 0) _paywallsOnScreen--;
    if (_paywallsOnScreen == 0) _applyPendingAssignment();
  }

  /// Unblocks the paywall and records which variant this user was shown.
  void _resolveOfferings() {
    if (_offeringsResolved) return;
    _offeringsResolved = true;
    _offeringsTimer?.cancel();
    _offeringsTimer = null;
    if (!(_offeringsCompleter?.isCompleted ?? true)) {
      _offeringsCompleter!.complete();
    }
    // Not awaited: the paywall unblocks now, while the tracking waits on the
    // store query so it can report a real price rather than a null one.
    unawaited(_trackVariantAssigned());
    notifyListeners();
  }

  /// Our own record of the assignment. RevenueCat's `recordPurchase` carries no
  /// offering identifier in observer mode, so this is the ground truth for the
  /// price test funnel rather than a duplicate of it.
  Future<void> _trackVariantAssigned() async {
    // The store query decides both the price and whether the assigned variant
    // is even buyable, so reporting before it lands would log a null price and
    // a false "missing from store" alarm.
    final queried = _productsQueried;
    if (queried != null && !queried.isCompleted) {
      await queried.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () {},
      );
    }
    final assignedId = _assignedProductId;
    final offeringId = _assignedOfferingId;
    // What RevenueCat picked, and what the paywall will actually show and
    // charge. These diverge when an assigned variant never loaded from the
    // store, and reporting only the first would credit a variant to a user who
    // was shown the legacy price.
    final productId = assignedId ?? kAnnualProductId;
    final effectiveId = annualProduct?.id ?? kAnnualProductId;
    final price = recurringPriceLabel(
      pickOffer(
        _products[effectiveId] ?? const [],
        wantTrial: _isEligibleForTrial == true,
      ),
    );
    if (assignedId != null && effectiveId != assignedId) {
      debugPrint(
        '[RC] MISMATCH: assigned "$assignedId" but the store never returned '
        'it — paywall is showing "$effectiveId" instead. Check that '
        '$assignedId is approved and available for sale.',
      );
    }
    if (_trackedVariantProductId == productId) return;
    _trackedVariantProductId = productId;
    // Nulls are omitted rather than sent: a null *super* property would ride
    // along on every event from here on, which is worse than an absent one.
    final monthlyId = _assignedMonthlyProductId;
    final properties = <String, dynamic>{
      'ab_product_id': productId,
      'ab_monthly_product_id': ?monthlyId,
      // Whether the user could actually pick monthly — a monthly SKU still in
      // review is assigned but not shown.
      'ab_monthly_shown': hasMonthlyPlan,
      'ab_assigned': assignedId != null,
      'ab_offering_id': ?offeringId,
      // The variant is only truly delivered when its price came from the store.
      'ab_shown_product_id': effectiveId,
      'ab_variant_delivered': assignedId != null && effectiveId == assignedId,
      // Conversion isn't comparable across trial states, so every variant event
      // needs to say which paywall the user was actually looking at.
      'ab_trial_eligible': _isEligibleForTrial,
    };
    // Rides along on Subscribe Button Tapped and Purchase Completed, making the
    // whole funnel sliceable by variant.
    MixpanelService.instance.registerSuperProperties(properties);
    MixpanelService.instance.track(
      'Paywall Variant Assigned',
      properties: {...properties, 'price': ?price},
    );
  }

  /// One-time (per install) sync so subscribers who purchased before
  /// RevenueCat was added still show up in its dashboard.
  void _backfillRevenueCatPurchases() {
    Future(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        if (prefs.getBool(_rcBackfillPrefsKey) ?? false) return;
        await rc.Purchases.syncPurchases();
        await prefs.setBool(_rcBackfillPrefsKey, true);
        debugPrint('[RC] One-time purchase backfill complete');
      } catch (e) {
        debugPrint('[RC] Backfill failed (will retry next launch): $e');
      }
    });
  }

  /// Reports a completed purchase/restore to RevenueCat. Fire-and-forget —
  /// tracking must never affect the purchase flow.
  void _syncPurchaseToRevenueCat(PurchaseDetails purchase) {
    if (!_revenueCatConfigured) return;
    Future(() async {
      try {
        if (Platform.isIOS && purchase.status == PurchaseStatus.purchased) {
          // StoreKit 2 observer mode: new purchases must be recorded
          // explicitly; renewals are observed automatically.
          await rc.Purchases.recordPurchase(purchase.productID);
        } else {
          await rc.Purchases.syncPurchases();
        }
        debugPrint('[RC] Purchase synced');
      } catch (e) {
        debugPrint('[RC] recordPurchase failed, falling back to sync: $e');
        try {
          await rc.Purchases.syncPurchases();
        } catch (e2) {
          debugPrint('[RC] Sync failed (non-fatal): $e2');
        }
      }
    });
  }

  Future<String?> _getAndroidId() async {
    try {
      return await _androidIdChannel.invokeMethod<String>('getAndroidId');
    } catch (e) {
      debugPrint('[Android] Failed to get ANDROID_ID: $e');
      return null;
    }
  }

  /// Asks Play whether this account can still start a free trial.
  ///
  /// Play answers by omission: `queryProductDetails` only returns offers the
  /// user is eligible for, so a spent trial offer simply isn't in the list.
  /// That's account-scoped and authoritative — unlike the ANDROID_ID/Firebase
  /// record this replaced, which is device-scoped (and per signing key, so a
  /// sideloaded build and a Play install disagreed on the same phone).
  ///
  /// A failed or empty query resolves to *not* eligible. Showing the plain
  /// paywall to someone who could have had a trial costs them nothing — Play
  /// still applies the trial at checkout — whereas promising one it won't
  /// honour is the failure this replaced.
  void _resolveAndroidTrialEligibility() {
    if (!Platform.isAndroid) return;
    final eligible = hasFreeTrialOffer(_annualOffers);
    if (_isEligibleForTrial == eligible) return;
    _isEligibleForTrial = eligible;
    debugPrint('[IAP] Play trial eligibility: $eligible');
    if (!eligible && _status == SubscriptionStatus.loading) {
      _status = SubscriptionStatus.cancelled;
    }
    notifyListeners();
  }

  Future<void> _recordAndroidSubscription() async {
    final androidId = await _getAndroidId();
    if (androidId == null) return;
    try {
      final ref = FirebaseDatabase.instance.ref('androidTrialIds/$androidId');
      final snapshot = await ref.get();
      if (snapshot.exists) return;
      await ref.set({'startedAt': DateTime.now().toUtc().toIso8601String()});
      debugPrint('[Android] Recorded subscription for ANDROID_ID: $androidId');
    } catch (e) {
      debugPrint('[Android] Failed to record subscription: $e');
    }
  }

  Future<bool> _checkTrialEligibility() async {
    try {
      // Deliberately the legacy SKU rather than the assigned A/B variant: intro
      // -offer eligibility is per subscription *group*, and every annual and
      // monthly product shares one, so the answer is identical for any of them
      // — and this one is guaranteed to exist. If any product ever moves to its
      // own group, this is the line that breaks (a lapsed user would get a
      // fresh trial on that plan).
      final result = await _storeKitChannel.invokeMethod<bool>(
        'checkTrialEligibility',
        kAnnualProductId,
      );
      return result ?? true;
    } catch (e) {
      debugPrint(
        '[IAP] Trial eligibility check failed (defaulting to eligible): $e',
      );
      return true;
    }
  }

  /// Awaitable by the paywall. Resolves once the A/B offering has landed or been
  /// given up on, so an impression can carry experiment context. Capped, and a
  /// no-op once already resolved — this must never hold a paywall open.
  Future<void> awaitOfferings() async {
    if (_offeringsResolved) return;
    final completer = _offeringsCompleter;
    if (completer == null || completer.isCompleted) return;
    await completer.future.timeout(
      const Duration(seconds: 8),
      onTimeout: () {},
    );
  }

  /// Awaitable by splash / login screens. Resolves once the launch subscription
  /// check completes (restored event or timeout), with a 3 s safety cap.
  Future<void> awaitLaunchCheck() async {
    final completer = _launchCheckCompleter;
    if (completer == null || completer.isCompleted) return;
    await completer.future.timeout(
      const Duration(seconds: 3),
      onTimeout: () {},
    );
  }

  void _startLaunchCheck() {
    _isLaunchCheck = true;
    final completer = Completer<void>();
    _launchCheckCompleter = completer;

    // Fallback: if StoreKit delivers no restored event within 4 s, no active subscription.
    _launchCheckTimer = Timer(const Duration(milliseconds: 4000), () {
      _completeLaunchCheck(SubscriptionStatus.freeTrial);
    });

    InAppPurchase.instance
        .restorePurchases()
        .then((_) {
          // On iOS the restore call returns only after StoreKit has sent every
          // current entitlement down the purchase stream. If none confirmed a
          // subscription by then, there isn't one — resolve now rather than
          // making a lapsed subscriber sit out the 4 s fallback. The short
          // delay lets the stream's events, sent first, be handled first.
          if (!Platform.isIOS) return;
          Future.delayed(const Duration(milliseconds: 500), () {
            if (_launchCheckCompleter == completer) {
              _completeLaunchCheck(SubscriptionStatus.freeTrial);
            }
          });
        })
        .catchError((e) {
          debugPrint('[Sub] Launch check restore error: $e');
          _completeLaunchCheck(SubscriptionStatus.freeTrial);
        });
  }

  void _completeLaunchCheck(SubscriptionStatus resolvedStatus) {
    if (!_isLaunchCheck) return;
    _isLaunchCheck = false;
    _launchCheckTimer?.cancel();
    _launchCheckTimer = null;
    if (!(_launchCheckCompleter?.isCompleted ?? true)) {
      _launchCheckCompleter!.complete();
    }
    _launchCheckCompleter = null;
    // A purchase is in flight — don't touch status or purchase flags.
    if (_purchaseInitiated) return;
    _lastCheckedAt = DateTime.now();
    if (resolvedStatus != SubscriptionStatus.active) {
      // No plan is active now, so nothing about the last one may linger.
      _activeProductId = null;
      _activePurchase = null;
    }
    // If no active subscription and StoreKit says not eligible for intro offer,
    // treat as lapsed subscriber (previously subscribed, trial already used).
    if (resolvedStatus == SubscriptionStatus.freeTrial &&
        _isEligibleForTrial == false) {
      _status = SubscriptionStatus.cancelled;
    } else {
      _status = resolvedStatus;
    }
    _purchasePending = false;
    notifyListeners();
  }

  /// Prices [ids] from the store, skipping any already loaded.
  ///
  /// Called twice per launch: once for the fallback SKU (so there is always a
  /// price even if RevenueCat never answers), then once for whichever product
  /// RevenueCat actually assigns. The purchase itself runs through
  /// `in_app_purchase`, so RevenueCat's own `StoreProduct` isn't enough — real
  /// [ProductDetails] are required before the subscribe button can do anything.
  Future<void> _loadProducts(Set<String> ids) async {
    final wanted = ids.where((id) => !_products.containsKey(id)).toSet();
    if (wanted.isEmpty) return;

    final available = await InAppPurchase.instance.isAvailable();
    if (!available) {
      debugPrint('[IAP] Store not available');
      return;
    }

    final response = await InAppPurchase.instance.queryProductDetails(wanted);
    if (response.notFoundIDs.isNotEmpty) {
      // Usually means a SKU isn't approved for sale yet — that variant would
      // silently fall back, so it's worth shouting about.
      debugPrint('[IAP] Products not found in store: ${response.notFoundIDs}');
    }
    if (response.productDetails.isNotEmpty) {
      // Play returns one entry per subscription *offer*, all sharing an id.
      // Keep them all: which offer gets bought is decided by pickOffer, and
      // whether a free-trial offer is present is how trial eligibility is
      // determined. Dropping all but the first threw both away.
      for (final product in response.productDetails) {
        (_products[product.id] ??= <ProductDetails>[]).add(product);
        debugPrint(
          '[IAP] Offer loaded: ${product.id}, price: ${product.price}, '
          'trial: ${offerIsFreeTrial(product)}',
        );
      }
      notifyListeners();
    } else {
      debugPrint('[IAP] No products returned from store for $wanted');
    }
  }

  /// Buys [plan]. A monthly purchase is only reachable when [hasMonthlyPlan]
  /// was true, so there's no fallback SKU to retry with for it.
  Future<void> buy(SubscriptionPlan plan) async {
    if (plan == SubscriptionPlan.annual && annualProduct == null) {
      await _loadProducts({?_assignedProductId, kAnnualProductId});
    }
    final product = productFor(plan);
    if (product == null) {
      _purchaseError =
          'Product not available. Check your App Store connection and try again.';
      notifyListeners();
      return;
    }
    await _startPurchase(product, PurchaseParam(productDetails: product));
  }

  /// Switches a monthly subscriber to annual.
  ///
  /// iOS: buying another product in the same subscription group *is* the
  /// switch — StoreKit replaces the old plan and handles any credit.
  /// Android: Play needs the old purchase named explicitly, or it sells the
  /// annual plan alongside the monthly one and the user pays for both.
  /// `withTimeProration` switches immediately and credits unused monthly time.
  Future<void> upgradeToAnnual() async {
    final product = upgradeAnnualProduct;
    if (product == null) {
      _purchaseError =
          'Annual plan not available. Check your connection and try again.';
      notifyListeners();
      return;
    }
    PurchaseParam param = PurchaseParam(productDetails: product);
    if (Platform.isAndroid) {
      final old = _activePurchase;
      if (old is! GooglePlayPurchaseDetails) {
        // Without it Play would double-bill — refuse rather than risk that.
        _purchaseError =
            'Couldn\'t find your current subscription. Tap Restore Purchases '
            'and try again.';
        notifyListeners();
        return;
      }
      param = GooglePlayPurchaseParam(
        productDetails: product,
        changeSubscriptionParam: ChangeSubscriptionParam(
          oldPurchaseDetails: old,
          replacementMode: ReplacementMode.withTimeProration,
        ),
      );
    }
    await _startPurchase(product, param);
  }

  Future<void> _startPurchase(
    ProductDetails product,
    PurchaseParam param,
  ) async {
    _lastPurchasedProductId = null;
    _purchaseError = null;
    _purchaseCancelled = false;
    _purchasePending = true;
    _purchaseInitiated = true;
    notifyListeners();

    // StoreKit 2 refuses to start a purchase while the same product has an
    // unfinished transaction, so clear any stragglers first.
    await _finishUnfinishedIosTransactions(productId: product.id);

    try {
      await InAppPurchase.instance.buyNonConsumable(purchaseParam: param);
    } on PlatformException catch (e) {
      if (e.code == _duplicateTransactionCode) {
        // One could still land between the sweep above and the purchase call.
        debugPrint('[IAP] Unfinished transaction blocked purchase — retrying');
        await _finishUnfinishedIosTransactions(productId: product.id);
        try {
          await InAppPurchase.instance.buyNonConsumable(purchaseParam: param);
          return;
        } catch (retryError) {
          debugPrint(
            '[IAP] Retry after finishing transactions failed: $retryError',
          );
        }
      } else {
        debugPrint('[IAP] Purchase failed to start: $e');
      }
      _failPurchaseStart();
    } catch (e) {
      debugPrint('[IAP] Purchase failed to start: $e');
      _failPurchaseStart();
    }
  }

  static const _duplicateTransactionCode = 'storekit_duplicate_product_object';

  /// Clears the pending state after a purchase couldn't even be started, with
  /// a readable message rather than a raw PlatformException string.
  void _failPurchaseStart() {
    _purchaseError =
        'Couldn\'t start the purchase. Please try again in a moment.';
    _purchasePending = false;
    _purchaseInitiated = false;
    notifyListeners();
  }

  /// Finishes StoreKit 2 transactions that were left unfinished — e.g. the app
  /// was killed, or the purchase stream wasn't listening, before
  /// completePurchase ran. While one exists for a product, StoreKit rejects
  /// new purchases of it with `storekit_duplicate_product_object`.
  ///
  /// Safe to finish: entitlement never rests on these events — the launch
  /// check re-reads current entitlements from Apple.
  Future<void> _finishUnfinishedIosTransactions({String? productId}) async {
    if (!Platform.isIOS) return;
    try {
      final unfinished = await SK2Transaction.unfinishedTransactions().timeout(
        const Duration(seconds: 5),
      );
      for (final transaction in unfinished) {
        if (productId != null && transaction.productId != productId) continue;
        final id = int.tryParse(transaction.id);
        if (id == null) continue;
        debugPrint(
          '[IAP] Finishing stale transaction ${transaction.id} '
          '(${transaction.productId})',
        );
        // finish() never completes if StoreKit can't find the transaction.
        await SK2Transaction.finish(id).timeout(const Duration(seconds: 5));
      }
    } catch (e) {
      debugPrint('[IAP] Could not finish stale transactions: $e');
    }
  }

  /// completePurchase that can't break the purchase-update loop. StoreKit 2
  /// cancel and pending events carry no transaction, and the plugin throws
  /// synchronously on the missing id — which used to abort handling of every
  /// other purchase in the same batch, leaving them unfinished.
  Future<void> _completeSafely(PurchaseDetails purchase) async {
    if (Platform.isIOS && purchase.purchaseID == null) return;
    try {
      await InAppPurchase.instance.completePurchase(purchase);
    } catch (e) {
      debugPrint('[IAP] completePurchase failed for ${purchase.productID}: $e');
    }
  }

  Future<void> restorePurchases() async {
    _purchaseError = null;
    _purchasePending = true;
    notifyListeners();
    try {
      await InAppPurchase.instance.restorePurchases();
    } catch (e) {
      _purchaseError = e.toString();
    } finally {
      // restorePurchases() only INITIATES the restore — results arrive via
      // purchaseStream. If there's nothing to restore the stream never fires,
      // so we must clear pending here.
      _purchasePending = false;
      notifyListeners();
    }
  }

  /// Remembers which subscription is active from a batch of store updates.
  ///
  /// During a launch check only `restored` events count — `purchased` ones
  /// there are stale transactions being drained. Annual wins over monthly if
  /// both show up, since that's the plan the user ends up on after a switch.
  void _noteActivePurchases(List<PurchaseDetails> purchases) {
    final active = purchases.where(
      (p) =>
          !_isExpiredTransaction(p) &&
          (p.status == PurchaseStatus.restored ||
              (!_isLaunchCheck && p.status == PurchaseStatus.purchased)),
    );
    if (active.isEmpty) return;
    final chosen =
        active
            .where((p) => isAnnualVariantProductId(p.productID))
            .firstOrNull ??
        active.first;
    _activeProductId = chosen.productID;
    _activePurchase = chosen;
    // Price the plan they're on, for the upgrade's savings maths. It may be
    // a monthly SKU this session's offering never loaded.
    if (isMonthlyVariantProductId(chosen.productID)) {
      unawaited(
        _loadProducts({chosen.productID}).catchError((Object e) {
          debugPrint('[IAP] Could not price active plan: $e');
        }),
      );
    }
  }

  void _onPurchaseUpdate(List<PurchaseDetails> purchases) {
    _noteActivePurchases(purchases);
    for (final purchase in purchases) {
      if (purchase.status == PurchaseStatus.pending) {
        _purchasePending = true;
        notifyListeners();
      } else if (purchase.status == PurchaseStatus.purchased ||
          purchase.status == PurchaseStatus.restored) {
        // Always complete the transaction unconditionally — Apple owns the
        // receipt and determines whether the subscription is valid.
        unawaited(_completeSafely(purchase));

        if (_isLaunchCheck) {
          // During the silent launch check, only a 'restored' event means an
          // active subscription. 'purchased' events are stale unfinished
          // transactions from prior sessions — drain them and let the timer
          // resolve status if no restored event follows.
          if (purchase.status == PurchaseStatus.restored &&
              _isExpiredTransaction(purchase)) {
            debugPrint(
              '[IAP] Launch check: ignoring expired ${purchase.productID}',
            );
          } else if (purchase.status == PurchaseStatus.restored) {
            debugPrint('[IAP] Launch check: active subscription confirmed');
            if (Platform.isAndroid) _recordAndroidSubscription();
            _completeLaunchCheck(SubscriptionStatus.active);
          } else {
            debugPrint('[IAP] Launch check: draining stale transaction');
          }
        } else {
          // Purchase attempt or explicit restore — ask Apple to confirm the
          // current subscription status rather than trusting the event alone.
          _lastActivationWasRestore =
              purchase.status == PurchaseStatus.restored;
          if (purchase.status == PurchaseStatus.purchased) {
            _lastPurchasedProductId = purchase.productID;
          }
          _purchaseInitiated = false;
          _validateInBackground(purchase);
          _syncPurchaseToRevenueCat(purchase);
          unawaited(GoMarketMeService.instance.syncTransactions());
          if (Platform.isAndroid) _recordAndroidSubscription();
          _startLaunchCheck();
        }
      } else if (purchase.status == PurchaseStatus.error) {
        if (_isLaunchCheck) {
          _completeLaunchCheck(SubscriptionStatus.freeTrial);
          unawaited(_completeSafely(purchase));
        } else {
          final wasPurchaseInitiated = _purchaseInitiated;
          _purchasePending = false;
          _purchaseInitiated = false;
          unawaited(_completeSafely(purchase));
          final isCancellation = _isCancellationError(purchase.error);
          final isAlreadyOwned = _isAlreadyOwnedError(purchase.error);
          if (isAlreadyOwned ||
              (Platform.isAndroid && wasPurchaseInitiated && !isCancellation)) {
            debugPrint(
              '[IAP] Android purchase error — attempting restore to sync',
            );
            restorePurchases();
          } else if (isCancellation) {
            _purchaseCancelled = true;
            notifyListeners();
          } else {
            _purchaseError = purchase.error?.message ?? 'Purchase failed.';
            notifyListeners();
          }
        }
      } else if (purchase.status == PurchaseStatus.canceled) {
        _purchasePending = false;
        _purchaseInitiated = false;
        _purchaseCancelled = true;
        notifyListeners();
        unawaited(_completeSafely(purchase));
      }
    }
  }

  bool _isCancellationError(IAPError? error) {
    if (error == null) return false;
    final code = error.code.toLowerCase();
    final message = error.message.toLowerCase();
    return code.contains('cancel') || message.contains('cancel');
  }

  bool _isAlreadyOwnedError(IAPError? error) {
    if (error == null) return false;
    final code = error.code.toLowerCase();
    final message = error.message.toLowerCase();
    return code.contains('already_owned') ||
        code.contains('itemalreadyowned') ||
        message.contains('already own') ||
        message.contains('already purchased');
  }

  void _validateInBackground(PurchaseDetails purchase) {
    Future(() async {
      final user = FirebaseAuth.instance.currentUser;
      if (user == null) {
        return; // No Firebase user yet — skip server validation.
      }
      try {
        String? androidId;
        if (Platform.isAndroid) {
          androidId = await _getAndroidId();
        }
        final callable = FirebaseFunctions.instance.httpsCallable(
          'validatePurchase',
        );
        await callable.call({
          'platform': Platform.isIOS ? 'apple' : 'google',
          'productId': purchase.productID,
          'purchaseToken': Platform.isAndroid
              ? purchase.verificationData.serverVerificationData
              : null,
          'receiptData': Platform.isIOS
              ? purchase.verificationData.serverVerificationData
              : null,
          'transactionId': purchase.purchaseID,
          if (Platform.isAndroid && androidId != null) 'androidId': androidId,
        });
        debugPrint('[IAP] Background server validation successful');
      } catch (e) {
        debugPrint('[IAP] Background server validation failed (non-fatal): $e');
      }
    });
  }

  /// Nudges listeners after review access flips the entitlement getters —
  /// `_status` itself is untouched, so nothing else would signal the change.
  void refreshEntitlement() => notifyListeners();

  void clearError() {
    _purchaseError = null;
    notifyListeners();
  }

  void clearCancelled() {
    _purchaseCancelled = false;
    notifyListeners();
  }

  /// Clears a stuck pending state when StoreKit silently drops a cancellation
  /// event. Only clears if still pending — no-op for successful purchases.
  void forceCancelPending() {
    if (!_purchasePending) return;
    _purchasePending = false;
    _purchaseCancelled = true;
    notifyListeners();
  }

  Future<void> deleteAccount() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    final uid = user.uid;

    final db = FirebaseDatabase.instance.ref();
    await Future.wait([
      db.child('users').child(uid).remove(),
      db.child('stockxTokens').child(uid).remove(),
      db.child('scans').child(uid).remove(),
    ]);

    reset();
  }

  void reset() {
    _initialized = false;
    _isLaunchCheck = false;
    _launchCheckTimer?.cancel();
    _launchCheckTimer = null;
    if (!(_launchCheckCompleter?.isCompleted ?? true)) {
      _launchCheckCompleter!.complete();
    }
    _launchCheckCompleter = null;
    _purchaseSubscription?.cancel();
    _status = SubscriptionStatus.loading;
    _products.clear();
    _assignedProductId = null;
    _assignedMonthlyProductId = null;
    _assignedOfferingId = null;
    _assignedOffering = null;
    _pendingAssignedProductId = null;
    _pendingAssignedMonthlyProductId = null;
    _pendingAssignedOfferingId = null;
    _pendingAssignedOffering = null;
    _trackedVariantProductId = null;
    _productsQueried = null;
    if (!(_offeringsCompleter?.isCompleted ?? true)) {
      _offeringsCompleter!.complete();
    }
    _offeringsCompleter = null;
    _offeringsResolved = false;
    _offeringsTimer?.cancel();
    _offeringsTimer = null;
    _purchasePending = false;
    _purchaseCancelled = false;
    _purchaseError = null;
    _purchaseInitiated = false;
    _isEligibleForTrial = null;
    _activeProductId = null;
    _activePurchase = null;
    _lastPurchasedProductId = null;
    _lastCheckedAt = null;
  }

  @override
  void dispose() {
    _launchCheckTimer?.cancel();
    _offeringsTimer?.cancel();
    _purchaseSubscription?.cancel();
    super.dispose();
  }
}
