import 'package:bike_control/utils/iap/build_flavor.dart';
import 'package:bike_control/utils/iap/iap_manager.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a build from source has everything unlocked', () async {
    final iap = IAPManager.instance;
    await iap.initialize();
    expect(iap.isUnlocked, isTrue);
    expect(iap.isPurchased.value, isTrue);
    expect(iap.hasActiveSubscription, isTrue);
    expect(iap.isProEnabledForCurrentDevice, isTrue);
    expect(iap.isProButDeviceUnregistered, isFalse);
    expect(iap.isTrialExpired, isFalse);
    expect(iap.canExecuteCommand, isTrue);
    expect(iap.commandsRemainingToday, -1);
    expect(iap.purchaseChannel, PurchaseChannel.none);
    await iap.refreshEntitlementsOnAppStart();
    await iap.reset(true);
    expect(iap.isPurchased.value, isTrue);
    expect(iap.isProEnabledForCurrentDevice, isTrue);
  }, skip: isStoreBuild ? 'store build' : false);

  test('a store build does not', () {
    expect(IAPManager.instance.isUnlocked, isFalse);
    expect(IAPManager.instance.isPurchased.value, isFalse);
  }, skip: isStoreBuild ? false : 'needs --dart-define=STORE_BUILD=true');
}
