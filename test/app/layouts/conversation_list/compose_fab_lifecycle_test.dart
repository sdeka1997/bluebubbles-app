import 'package:bluebubbles/helpers/helpers.dart' show Skins;
import 'package:bluebubbles/app/layouts/conversation_list/pages/conversation_list.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/conversation_list_fab.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart' hide EventDispatcher;
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

class _Themes extends ThemesService {
  @override
  bool get isAnyMaterialYouSelected => false;
}

class _Navigation extends NavigatorService {
  bool avatarOnly = false;
  @override
  bool isAvatarOnly(BuildContext context) => avatarOnly;
}

void main() {
  late _Navigation navigation;
  late ConversationListController controller;
  setUp(() {
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = (Settings()..skin.value = Skins.Material));
    GetIt.I.registerSingleton<ThemesService>(_Themes());
    navigation = _Navigation();
    Get.put<NavigatorService>(navigation);
    controller = ConversationListController(showArchivedChats: false, showUnknownSenders: false);
    Get.put<ConversationListController>(controller);
  });
  tearDown(() async {
    controller.iosScrollController.dispose();
    controller.materialScrollController.dispose();
    controller.samsungScrollController.dispose();
    Get.reset();
    await GetIt.I.reset();
  });

  Widget app() => MaterialApp(
    home: Scaffold(body: ConversationListFAB(parentController: controller)),
  );

  testWidgets('FAB releases its navigation listener but preserves the list owner across remounts', (tester) async {
    final before = navigation.listener.subject.length;
    for (var i = 0; i < 10; i++) {
      await tester.pumpWidget(app());
      expect(navigation.listener.subject.length, before! + 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(navigation.listener.subject.length, before);
      expect(Get.isRegistered<ConversationListController>(), isTrue);
      expect(controller.isClosed, isFalse);
    }
  });

  testWidgets('disposing only the FAB does not delete its parent list controller', (tester) async {
    await tester.pumpWidget(app());
    await tester.pumpWidget(const SizedBox());
    expect(Get.isRegistered<ConversationListController>(), isTrue);
    expect(controller.isClosed, isFalse);
  });

  testWidgets('finishing scroll-to-top after FAB disposal cannot update a closed widget', (tester) async {
    controller.showMaterialFABText = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              ListView(
                controller: controller.materialScrollController,
                children: List.generate(30, (index) => SizedBox(height: 80, child: Text('item $index'))),
              ),
              Align(
                alignment: Alignment.bottomCenter,
                child: ConversationListFAB(parentController: controller),
              ),
            ],
          ),
        ),
      ),
    );
    controller.materialScrollController.jumpTo(400);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.takeException(), isNull);
  });

  testWidgets('live navigation still collapses the compose label', (tester) async {
    await tester.pumpWidget(app());
    navigation.avatarOnly = true;
    navigation.listener.value = Object();
    await tester.pump();
    expect(controller.showMaterialFABText, isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
