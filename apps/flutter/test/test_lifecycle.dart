import 'package:flutter/widgets.dart';

extension TestLifecycle on WidgetsBinding {
  void setTestLifecycleState(AppLifecycleState target) {
    if (lifecycleState == target) return;
    const activeStates = [
      AppLifecycleState.resumed,
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ];
    if (target == AppLifecycleState.detached) {
      setTestLifecycleState(AppLifecycleState.paused);
      handleAppLifecycleStateChanged(target);
      return;
    }
    if (lifecycleState == null ||
        lifecycleState == AppLifecycleState.detached) {
      handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
    var index = activeStates.indexOf(lifecycleState!);
    final destination = activeStates.indexOf(target);
    while (index != destination) {
      index += index < destination ? 1 : -1;
      handleAppLifecycleStateChanged(activeStates[index]);
    }
  }
}
