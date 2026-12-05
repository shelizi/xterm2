import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm2/src/ui/custom_text_edit.dart';
import 'package:xterm2/xterm.dart';

void main() {
  testWidgets('cancelled IME does not swallow English after focus returns',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final terminalFocus = FocusNode();
    final otherFocus = FocusNode();
    final output = <String>[];
    final terminal = Terminal(
      platform: TerminalTargetPlatform.windows,
      onOutput: output.add,
    );
    try {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Column(children: [
            Expanded(
              child: TerminalView(
                terminal,
                focusNode: terminalFocus,
                autofocus: true,
              ),
            ),
            Focus(focusNode: otherFocus, child: const SizedBox(height: 40)),
          ]),
        ),
      ));
      await tester.pumpAndSettle();
      final state =
          tester.state<CustomTextEditState>(find.byType(CustomTextEdit));
      expect(state.hasInputConnection, isTrue);
      await _key(tester, LogicalKeyboardKey.keyA, 'a');
      expect(output.join(), 'a');

      await _compose(tester, 'ㄋ');
      await _key(tester, LogicalKeyboardKey.keyN, 'n');
      expect(output.join(), 'a', reason: 'Active IME still owns its keys');

      otherFocus.requestFocus();
      await tester.pumpAndSettle();
      expect(state.hasInputConnection, isFalse);
      expect(state.currentTextEditingValue!.composing.isCollapsed, isTrue);
      terminalFocus.requestFocus();
      await tester.pumpAndSettle();
      expect(state.hasInputConnection, isTrue);
      await _key(tester, LogicalKeyboardKey.keyB, 'b');
      expect(output.join(), 'ab');

      // A new Chinese composition must still commit once, without Enter.
      await _compose(tester, '你');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(output.join(), 'ab');
      tester.testTextInput.updateEditingValue(const TextEditingValue(
        text: '你',
        selection: TextSelection.collapsed(offset: 1),
      ));
      await tester.pump();
      expect(output.join(), 'ab你');
      await tester.pump(const Duration(milliseconds: 60));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(output.join(), 'ab你\r');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      terminalFocus.dispose();
      otherFocus.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('explicit close clears composition and prior text buffer',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final focus = FocusNode();
    final inserted = <String>[];
    final composing = <String?>[];
    try {
      await tester.pumpWidget(MaterialApp(
        home: CustomTextEdit(
          focusNode: focus,
          autofocus: true,
          onInsert: inserted.add,
          onDelete: () {},
          onComposing: composing.add,
          onAction: (_) {},
          onKeyEvent: (_, __) => KeyEventResult.ignored,
          child: const SizedBox.expand(),
        ),
      ));
      await tester.pumpAndSettle();
      final state =
          tester.state<CustomTextEditState>(find.byType(CustomTextEdit));
      await _compose(tester, 'ㄅ');
      expect(composing.last, 'ㄅ');
      state.requestKeyboard();
      expect(state.currentTextEditingValue!.composing.isCollapsed, isFalse,
          reason: 'Showing the same connection must not cancel an active IME');
      state.closeKeyboard();
      await tester.pumpAndSettle();
      expect(state.hasInputConnection, isFalse);
      expect(state.currentTextEditingValue!.text, isEmpty);
      expect(composing.last, isNull);
      expect(inserted, isEmpty, reason: 'Cancellation must not send phonetics');

      state.requestKeyboard();
      expect(state.hasInputConnection, isTrue);
      tester.testTextInput.enterText('a');
      await tester.pump();
      expect(inserted, ['a']);
      state.closeKeyboard();
      state.requestKeyboard();
      tester.testTextInput.enterText('ab');
      await tester.pump();
      expect(inserted, ['a', 'ab'], reason: 'Do not reuse an old text prefix');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      focus.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });
  testWidgets(
      'native client close cancels composition without detaching a new client',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final focus = FocusNode();
    final output = <String>[];
    final terminal = Terminal(
      platform: TerminalTargetPlatform.windows,
      onOutput: output.add,
    );
    try {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: TerminalView(terminal, autofocus: true, focusNode: focus),
        ),
      ));
      await tester.pumpAndSettle();
      final state =
          tester.state<CustomTextEditState>(find.byType(CustomTextEdit));
      await _compose(tester, 'ㄅ');
      final clientId = (tester.testTextInput.log
              .lastWhere((call) => call.method == 'TextInput.setClient')
              .arguments as List)
          .first;
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        SystemChannels.textInput.name,
        SystemChannels.textInput.codec.encodeMethodCall(
          MethodCall('TextInputClient.onConnectionClosed', [clientId]),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(state.hasInputConnection, isFalse);
      expect(state.currentTextEditingValue!.composing.isCollapsed, isTrue);
      expect(output, isEmpty);

      state.requestKeyboard();
      expect(state.hasInputConnection, isTrue);
      await _key(tester, LogicalKeyboardKey.keyX, 'x');
      expect(output.join(), 'x');
      await _compose(tester, '好');
      tester.testTextInput.updateEditingValue(const TextEditingValue(
        text: '好',
        selection: TextSelection.collapsed(offset: 1),
      ));
      await tester.pump();
      expect(output.join(), 'x好');
      await tester.pump(const Duration(milliseconds: 60));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      focus.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

Future<void> _compose(WidgetTester tester, String text) async {
  tester.testTextInput.updateEditingValue(TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: text.length),
    composing: TextRange(start: 0, end: text.length),
  ));
  await tester.pump();
}

Future<void> _key(
    WidgetTester tester, LogicalKeyboardKey key, String character) async {
  await tester.sendKeyDownEvent(key, character: character);
  await tester.sendKeyUpEvent(key);
}
