import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm2/src/ui/custom_text_edit.dart';
import 'package:xterm2/xterm.dart';

void main() {
  // Regression scenarios from upstream 7ba5af0 and 6a6b8b1, also run on
  // Windows because the Classic desktop currently uses the older UI fork.
  testWidgets(
      'desktop IME preserves consecutive syllables and committed prefix',
      (tester) async {
    final focus = FocusNode();
    final output = <String>[];
    final terminal = Terminal(onOutput: output.add);
    try {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: TerminalView(terminal, autofocus: true, focusNode: focus),
        ),
      ));
      await tester.pumpAndSettle();
      final state =
          tester.state<CustomTextEditState>(find.byType(CustomTextEdit));
      tester.testTextInput.log.clear();
      TextEditingValue platform(String text, {int composing = 0}) =>
          TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: text.length),
            composing: composing == 0
                ? TextRange.empty
                : TextRange(start: text.length - composing, end: text.length),
          );
      for (final value in [
        platform('ㅎ', composing: 1),
        platform('하', composing: 1),
        platform('한', composing: 1),
      ]) {
        tester.testTextInput.updateEditingValue(value);
        await tester.pump();
        expect(output, isEmpty);
      }
      tester.testTextInput.updateEditingValue(platform('한ㄱ', composing: 1));
      await tester.pump();
      expect(output.join(), '한');
      for (final value in [
        platform('한그', composing: 1),
        platform('한글', composing: 1),
        platform('한글'),
        platform('한글 '),
        platform('한글 '),
      ]) {
        tester.testTextInput.updateEditingValue(value);
        await tester.pump();
      }
      expect(output.join(), '한글 ');
      expect(state.currentTextEditingValue!.text, '한글 ');
      expect(
          tester.testTextInput.log.where(
            (call) => call.method == 'TextInput.setEditingState',
          ),
          isEmpty,
          reason: 'Desktop IME updates must not clear native text');
      await tester.pump(const Duration(milliseconds: 60));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(output.join(), '한글 \r');
      expect(state.currentTextEditingValue!.text, '');
      expect(tester.testTextInput.editingState?['text'], '');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      focus.dispose();
    }
  },
      variant: TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.macOS,
        TargetPlatform.linux,
      }));

  testWidgets('desktop IME rewrites committed content without duplicating it',
      (tester) async {
    final focus = FocusNode();
    final output = <String>[];
    try {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: TerminalView(
          Terminal(onOutput: output.add),
          autofocus: true,
          focusNode: focus,
        )),
      ));
      await tester.pumpAndSettle();
      tester.testTextInput.enterText('ab');
      await tester.pump();
      tester.testTextInput.enterText('ac');
      await tester.pump();
      expect(output, ['ab', '\x7f', 'c']);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      focus.dispose();
    }
  },
      variant: TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.macOS,
        TargetPlatform.linux,
      }));

  testWidgets('IME commit extending preedit preserves the first character',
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
      await _compose(tester, '你');
      expect(output, isEmpty);
      tester.testTextInput.updateEditingValue(const TextEditingValue(
        text: '你好',
        selection: TextSelection.collapsed(offset: 2),
      ));
      await tester.pump();
      expect(output.join(), '你好');
      await tester.pump(const Duration(milliseconds: 60));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      focus.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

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
      // Upstream now leaves ordinary desktop printable keys to TextInput.
      expect(output, isEmpty);
      tester.testTextInput.enterText('a');
      await tester.pump();
      expect(output.join(), 'a');

      await _compose(tester, 'aㄋ', committedPrefixLength: 1);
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
      expect(output.join(), 'a');
      tester.testTextInput.enterText('b');
      await tester.pump();
      expect(output.join(), 'ab');

      // A new Chinese composition must still commit once, without Enter.
      await _compose(tester, 'b你', committedPrefixLength: 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(output.join(), 'ab');
      tester.testTextInput.updateEditingValue(const TextEditingValue(
        text: 'b你',
        selection: TextSelection.collapsed(offset: 2),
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
      expect(output, isEmpty);
      tester.testTextInput.enterText('x');
      await tester.pump();
      expect(output.join(), 'x');
      await _compose(tester, 'x好', committedPrefixLength: 1);
      tester.testTextInput.updateEditingValue(const TextEditingValue(
        text: 'x好',
        selection: TextSelection.collapsed(offset: 2),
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

Future<void> _compose(WidgetTester tester, String text,
    {int committedPrefixLength = 0}) async {
  tester.testTextInput.updateEditingValue(TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: text.length),
    composing: TextRange(start: committedPrefixLength, end: text.length),
  ));
  await tester.pump();
}

Future<void> _key(
    WidgetTester tester, LogicalKeyboardKey key, String character) async {
  await tester.sendKeyDownEvent(key, character: character);
  await tester.sendKeyUpEvent(key);
}
