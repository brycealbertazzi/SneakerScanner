import 'package:flutter_test/flutter_test.dart';
import 'package:purchases_flutter/purchases_flutter.dart' as rc;

import 'package:sneakscan/services/subscription_service.dart';

void main() {
  const free = rc.Price('Free', 0, 'USD');
  const full = rc.Price(r'$89.99', 89990000, 'USD');

  rc.PricingPhase phase(rc.PeriodUnit unit, int value, rc.Price price) =>
      rc.PricingPhase(rc.Period(unit, value, ''), null, 1, price, null);

  rc.SubscriptionOption option({rc.PricingPhase? freePhase}) =>
      rc.SubscriptionOption(
        'opt',
        'sneakscan_annual_8999:annual',
        'sneakscan_annual_8999',
        [?freePhase, phase(rc.PeriodUnit.year, 1, full)],
        const [],
        freePhase == null,
        const rc.Period(rc.PeriodUnit.year, 1, 'P1Y'),
        false,
        phase(rc.PeriodUnit.year, 1, full),
        freePhase,
        null,
        null,
        null,
      );

  rc.StoreProduct product({
    rc.IntroductoryPrice? intro,
    rc.SubscriptionOption? defaultOption,
    List<rc.SubscriptionOption>? options,
  }) => rc.StoreProduct(
    'sneakscan_annual_8999',
    '',
    '',
    89.99,
    r'$89.99',
    'USD',
    introductoryPrice: intro,
    defaultOption: defaultOption,
    subscriptionOptions: options,
  );

  test('App Store: a free intro offer of 2 weeks is 14 days', () {
    final p = product(
      intro: const rc.IntroductoryPrice(
        0,
        r'$0.00',
        'P2W',
        1,
        rc.PeriodUnit.week,
        2,
      ),
    );
    expect(SubscriptionService.freeTrialDays(p), 14);
  });

  test('App Store: a 7-day free intro offer is 7 days', () {
    final p = product(
      intro: const rc.IntroductoryPrice(
        0,
        r'$0.00',
        'P7D',
        1,
        rc.PeriodUnit.day,
        7,
      ),
    );
    expect(SubscriptionService.freeTrialDays(p), 7);
  });

  test('App Store: a paid intro offer is not a free trial', () {
    final p = product(
      intro: const rc.IntroductoryPrice(
        0.99,
        r'$0.99',
        'P1W',
        1,
        rc.PeriodUnit.week,
        1,
      ),
    );
    expect(SubscriptionService.freeTrialDays(p), isNull);
  });

  test('Play: the default option\'s free phase sets the length', () {
    final p = product(
      defaultOption: option(freePhase: phase(rc.PeriodUnit.day, 14, free)),
    );
    expect(SubscriptionService.freeTrialDays(p), 14);
  });

  test('Play: falls back to any option with a free phase', () {
    final p = product(
      defaultOption: option(),
      options: [
        option(),
        option(freePhase: phase(rc.PeriodUnit.week, 1, free)),
      ],
    );
    expect(SubscriptionService.freeTrialDays(p), 7);
  });

  test('App Store: a 1-month free intro offer stays in months', () {
    final p = product(
      intro: const rc.IntroductoryPrice(
        0,
        r'$0.00',
        'P1M',
        1,
        rc.PeriodUnit.month,
        1,
      ),
    );
    expect(SubscriptionService.freeTrialLength(p), const TrialLength.months(1));
    expect(SubscriptionService.freeTrialLength(p)!.label, '1 month');
  });

  test('Play: a 1-month free phase stays in months', () {
    final p = product(
      defaultOption: option(freePhase: phase(rc.PeriodUnit.month, 1, free)),
    );
    expect(SubscriptionService.freeTrialLength(p), const TrialLength.months(1));
  });

  test('week trials become days, labelled in days', () {
    final p = product(
      defaultOption: option(freePhase: phase(rc.PeriodUnit.week, 2, free)),
    );
    expect(SubscriptionService.freeTrialLength(p), const TrialLength.days(14));
    expect(SubscriptionService.freeTrialLength(p)!.label, '14 day');
  });

  test('no trial at all is null, so callers fall back', () {
    expect(SubscriptionService.freeTrialDays(product()), isNull);
    expect(SubscriptionService.freeTrialDays(null), isNull);
  });
}
