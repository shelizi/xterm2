import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'input_trace.dart' if (dart.library.io) 'input_trace_io.dart';

/// Marks a subtree whose [CustomTextEdit] must open its platform input
/// connection at mount time instead of waiting for real focus.
///
/// A detached native window is created hidden and only becomes visible after
/// the host calls `completeShow`. The hidden view never receives focus, so the
/// usual focus-driven attach would not run at all, and the platform would
/// silently drop every keystroke queued between window creation and the first
/// focus. Attaching eagerly while the window is hidden lets the host order
/// `setClient` before `show`, after which no keystroke can outrun the client.
class EarlyInputAttachScope extends InheritedWidget {
  const EarlyInputAttachScope({super.key, required super.child});

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<EarlyInputAttachScope>() !=
      null;

  @override
  bool updateShouldNotify(EarlyInputAttachScope oldWidget) => false;
}

class CustomTextEdit extends StatefulWidget {
  CustomTextEdit({
    super.key,
    required this.child,
    required this.onInsert,
    required this.onDelete,
    required this.onComposing,
    required this.onAction,
    required this.onKeyEvent,
    this.onSelector,
    required this.focusNode,
    this.autofocus = false,
    this.readOnly = false,
    // this.initEditingState = TextEditingValue.empty,
    this.inputType = TextInputType.text,
    this.inputAction = TextInputAction.newline,
    this.keyboardAppearance = Brightness.light,
    this.deleteDetection = false,
    this.viewId,
  });

  final Widget child;

  final void Function(String) onInsert;

  final void Function() onDelete;

  final void Function(String?) onComposing;

  final void Function(TextInputAction) onAction;

  final KeyEventResult Function(FocusNode, KeyEvent) onKeyEvent;

  /// A native editing command that remains after an IME consumes the key.
  final void Function(String selector)? onSelector;

  final FocusNode focusNode;

  final bool autofocus;

  final bool readOnly;

  final TextInputType inputType;

  final TextInputAction inputAction;

  final Brightness keyboardAppearance;

  final bool deleteDetection;

  final int? viewId;

  @override
  CustomTextEditState createState() => CustomTextEditState();
}

class CustomTextEditState extends State<CustomTextEdit> {
  TextInputConnection? _connection;
  _TerminalTextInputClient? _client;
  int? _attachedViewId;

  /// The platform keeps a single input client per view. A second [CustomTextEdit]
  /// in the same view that attaches (early-attach scopes do this before focus)
  /// silently replaces the current client while the first connection's local
  /// `attached` flag stays true. Tracking the owner lets a focused field reclaim
  /// the client instead of trusting a stale flag.
  static final Map<int, CustomTextEditState> _attachedOwners = {};
  Timer? _suppressEnterTimer;
  Timer? _macShortcutEchoTimer;
  String? _macShortcutEcho;
  Stopwatch? _macSubmitEcho;

  /// While a post-commit guard is armed, Enter-shaped input is the echo of
  /// the key that closed the IME composer, not a deliberate submit.
  static const _enterReplayGuard = Duration(milliseconds: 50);
  static const _macShortcutEchoGuard = Duration(milliseconds: 250);

  @override
  void initState() {
    widget.focusNode.addListener(_onFocusChange);
    super.initState();
  }

  @override
  void didUpdateWidget(CustomTextEdit oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (widget.focusNode != oldWidget.focusNode) {
      oldWidget.focusNode.removeListener(_onFocusChange);
      widget.focusNode.addListener(_onFocusChange);
    }

    final viewChanged = widget.viewId != oldWidget.viewId;
    if (!_shouldCreateInputConnection) {
      _closeInputConnectionIfNeeded();
    } else if (viewChanged && hasInputConnection) {
      _closeInputConnectionIfNeeded();
      _openInputConnection();
    } else if (oldWidget.readOnly && widget.focusNode.hasFocus) {
      _openInputConnection();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final viewId = _viewIdForConnection();
    if (hasInputConnection && viewId != _attachedViewId) {
      _closeInputConnectionIfNeeded();
      _openInputConnection();
      return;
    }
    // A subtree marked eager must attach before the OS window is shown:
    // a hidden detached view never receives focus, so the focus-driven path
    // below would leave the platform client unset and the window would open
    // with every early keystroke dropped at the embedder.
    if (EarlyInputAttachScope.of(context) &&
        _shouldCreateInputConnection &&
        !hasInputConnection) {
      _openInputConnection();
      return;
    }
    // A FocusNode can already hold focus before this state mounts (autofocus
    // resolving, a node reparented between windows). The focus listener never
    // sees that transition, so the connection would stay closed until another
    // focus change and every keystroke in between would be dropped.
    _openOrCloseInputConnectionIfNeeded();
  }

  @override
  void dispose() {
    _suppressEnterTimer?.cancel();
    _macShortcutEchoTimer?.cancel();
    widget.focusNode.removeListener(_onFocusChange);
    _closeInputConnectionIfNeeded(notifyComposing: false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      onKeyEvent: _onKeyEvent,
      child: widget.child,
    );
  }

  bool get hasInputConnection => _connection != null && _connection!.attached;

  void requestKeyboard() {
    if (widget.focusNode.hasFocus) {
      _openInputConnection();
    } else {
      widget.focusNode.requestFocus();
    }
  }

  void closeKeyboard() {
    _closeInputConnectionIfNeeded();
  }

  void setEditingState(TextEditingValue value) {
    _currentEditingState = value;
    _connection?.setEditingState(value);
  }

  void setEditableRect(Rect rect, Rect caretRect) {
    if (!hasInputConnection) {
      return;
    }

    _connection?.setEditableSizeAndTransform(
      rect.size,
      Matrix4.translationValues(rect.left, rect.top, 0),
    );

    _connection?.setCaretRect(caretRect);
  }

  void _onFocusChange() {
    traceTerminalInput(
      'focusChange has=${widget.focusNode.hasFocus} attached=$_attachedViewId',
    );
    _openOrCloseInputConnectionIfNeeded();
  }

  /// A macOS Command shortcut can arrive twice: once as a handled key event
  /// and again as a printable updateEditingValue from the native text client.
  /// Discard only that shortcut character, and only briefly.
  void suppressMacShortcutTextEcho(String character) {
    if (defaultTargetPlatform != TargetPlatform.macOS ||
        !hasInputConnection ||
        character.isEmpty) {
      return;
    }
    _macShortcutEcho = character.toLowerCase();
    _macShortcutEchoTimer?.cancel();
    _macShortcutEchoTimer = Timer(
      _macShortcutEchoGuard,
      _clearMacShortcutTextEcho,
    );
  }

  void _clearMacShortcutTextEcho() {
    _macShortcutEcho = null;
    _macShortcutEchoTimer?.cancel();
    _macShortcutEchoTimer = null;
  }

  bool _consumeMacShortcutTextEcho(String insertedText) {
    final echo = _macShortcutEcho;
    if (echo == null || insertedText.isEmpty) {
      return false;
    }
    _clearMacShortcutTextEcho();
    return insertedText.toLowerCase() == echo;
  }

  void _forwardTextInputInsert(String text) {
    if (!_consumeMacShortcutTextEcho(text)) {
      widget.onInsert(text);
    }
  }

  KeyEventResult _onKeyEvent(FocusNode focusNode, KeyEvent event) {
    traceTerminalInput(
      'client ${event.runtimeType} label=${event.logicalKey.keyLabel} char=${event.character} composing=${!_currentEditingState.composing.isCollapsed} view=$_attachedViewId',
    );
    // A fresh unmodified printable key after Cmd+V is genuine user input,
    // not the delayed text-client echo of the previous shortcut.
    if (_macShortcutEcho != null &&
        event is KeyDownEvent &&
        !HardwareKeyboard.instance.isMetaPressed &&
        (event.character?.isNotEmpty == true ||
            event.logicalKey.keyLabel.runes.length == 1 ||
            event.logicalKey == LogicalKeyboardKey.space)) {
      _clearMacShortcutTextEcho();
    }
    if (_currentEditingState.composing.isCollapsed) {
      if (_suppressesReplayEnter(event)) {
        return KeyEventResult.skipRemainingHandlers;
      }
      if (event is KeyDownEvent) {
        _macSubmitEcho = null;
      }
      // Upstream keyOutput distinguishes IME-owned printable characters
      // from negotiated Kitty keys and ASCII repeats.
      final result = widget.onKeyEvent(focusNode, event);
      if (result == KeyEventResult.handled && _keepsEditingText) {
        _resetEditingState();
        if (defaultTargetPlatform == TargetPlatform.macOS &&
            event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.enter) {
          _macSubmitEcho = Stopwatch()..start();
        }
      }
      return result;
    }

    // The IME owns every key while composition is open. Enter only selects a
    // candidate or closes the composer; forwarding it would submit a command
    // the user is still editing.
    return KeyEventResult.skipRemainingHandlers;
  }

  void _openOrCloseInputConnectionIfNeeded() {
    if (widget.focusNode.hasFocus && widget.focusNode.consumeKeyboardToken()) {
      _openInputConnection();
    } else if (!widget.focusNode.hasFocus) {
      _closeInputConnectionIfNeeded();
    }
  }

  bool get _shouldCreateInputConnection => kIsWeb || !widget.readOnly;

  int? _viewIdForConnection() {
    return widget.viewId ??
        View.maybeOf(context)?.viewId ??
        PlatformDispatcher.instance.implicitView?.viewId;
  }

  void _openInputConnection() {
    if (!_shouldCreateInputConnection) {
      return;
    }
    traceTerminalInput(
      'open requestedView=${widget.viewId} resolved=${_viewIdForConnection()} attached=$_attachedViewId has=$hasInputConnection',
    );

    if (hasInputConnection) {
      final viewId = _viewIdForConnection();
      if (_attachedOwners[viewId] == this) {
        _connection!.show();
      } else {
        // Another client in this view attached after us. The platform no
        // longer routes input here; close and re-attach to reclaim it.
        _closeInputConnectionIfNeeded();
        _openInputConnection();
      }
    } else {
      final viewId = _viewIdForConnection();
      if (viewId == null) {
        return;
      }
      // A new platform client starts with an empty composition/buffer. Keep
      // the local state in sync before attaching, including after a native
      // disconnect or an interrupted IME composition.
      _resetLocalInputState();
      final config = TextInputConfiguration(
        viewId: viewId,
        inputType: widget.inputType,
        inputAction: widget.inputAction,
        keyboardAppearance: widget.keyboardAppearance,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
      );

      _client?.detach();
      final client = _TerminalTextInputClient(this);
      _client = client;
      _connection = TextInput.attach(client, config);

      _connection!.show();

      // setEditableRect(Rect.zero, Rect.zero);

      _connection!.setEditingState(_initEditingState);
      _attachedViewId = viewId;
      _attachedOwners[viewId] = this;
    }
  }

  void _closeInputConnectionIfNeeded({
    bool notifyComposing = true,
    bool platformAlreadyClosed = false,
  }) {
    traceTerminalInput(
      'close attached=$_attachedViewId has=$hasInputConnection editing="${_currentEditingState.text}"',
    );
    if (!platformAlreadyClosed && hasInputConnection) {
      final viewId = _attachedViewId;
      if (viewId != null && _attachedOwners[viewId] == this) {
        _connection!.close();
      } else {
        // A newer client already owns this view's platform channel (e.g. a
        // detached tab switch mounts its replacement before this state is
        // disposed). clearClient would detach *that* client, so only the
        // recorded owner may send it; here we just drop the stale handle.
        _connection = null;
      }
    }
    if (_attachedOwners[_attachedViewId] == this) {
      _attachedOwners.remove(_attachedViewId);
    }
    _attachedViewId = null;
    _client?.detach();
    _client = null;
    _connection = null;
    _resetLocalInputState(notifyComposing: notifyComposing);
  }

  void _resetLocalInputState({bool notifyComposing = true}) {
    final wasComposing = !_currentEditingState.composing.isCollapsed;
    _currentEditingState = _initEditingState;
    _sent = '';
    _clearMacShortcutTextEcho();
    _macSubmitEcho = null;
    _suppressEnterTimer?.cancel();
    _suppressEnterTimer = null;
    if (!wasComposing || !notifyComposing) return;

    // Closing a client can happen during widget updates or disposal. Defer
    // the parent overlay update until it is safe, and do not clear a new
    // composition that started in the meantime.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _currentEditingState.composing.isCollapsed) {
        widget.onComposing(null);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  TextEditingValue get _initEditingState => widget.deleteDetection
      ? const TextEditingValue(
          text: '  ',
          selection: TextSelection.collapsed(offset: 2),
        )
      : const TextEditingValue(
          text: '',
          selection: TextSelection.collapsed(offset: 0),
        );

  late var _currentEditingState = _initEditingState.copyWith();

  // Backport SoFluffyOS/xterm2 7ba5af0 and 6a6b8b1 (5.6.0):
  // keep desktop IME text and track what actually reached the terminal.
  // Clearing after every commit races an IME that starts the next syllable
  // in the same key event. Preedit text must never count as already sent.
  String _sent = '';
  static const _maximumEditingLength = 4096;

  bool get _keepsEditingText {
    if (kIsWeb || widget.deleteDetection) {
      return false;
    }
    return switch (defaultTargetPlatform) {
      TargetPlatform.macOS ||
      TargetPlatform.windows ||
      TargetPlatform.linux =>
        true,
      _ => false,
    };
  }

  void _resetEditingState() {
    _sent = '';
    if (_currentEditingState.text == _initEditingState.text) {
      return;
    }
    _currentEditingState = _initEditingState;
    _connection?.setEditingState(_initEditingState);
  }

  // Upstream 6a6b8b1: compare committed content by rune, including IME
  // rewrites of text that has already been committed.
  void _sendCommitted(String committed) {
    if (committed == _sent) {
      return;
    }
    final sentRunes = _sent.runes.toList();
    final committedRunes = committed.runes.toList();
    var kept = 0;
    while (kept < sentRunes.length &&
        kept < committedRunes.length &&
        sentRunes[kept] == committedRunes[kept]) {
      kept++;
    }
    _sent = committed;
    for (var removed = kept; removed < sentRunes.length; removed++) {
      widget.onDelete();
    }
    if (kept < committedRunes.length) {
      widget.onInsert(String.fromCharCodes(committedRunes.sublist(kept)));
    }
  }

  TextEditingValue? get currentTextEditingValue {
    return _currentEditingState;
  }

  void updateEditingValue(TextEditingValue value) {
    final previousText = _currentEditingState.text;
    final wasComposing = !_currentEditingState.composing.isCollapsed;
    _currentEditingState = value;
    traceTerminalInput(
      'edit text="${value.text}" sel=${value.selection.start}:${value.selection.end} composing=${value.composing.start}:${value.composing.end}',
    );

    if (_keepsEditingText) {
      final text = value.text;
      final composing = value.composing;
      final isComposing = composing.isValid && !composing.isCollapsed;
      final committedEnd = isComposing ? composing.start : text.length;
      final initLength = _initEditingState.text.length;
      final committed = committedEnd < initLength
          ? ''
          : text.substring(initLength, committedEnd);

      // Preserve Alera's existing macOS native paste echo guard. A discarded
      // shortcut echo is not committed terminal text and must not become a
      // prefix (or a later Backspace) in the upstream tracking model.
      if (isComposing || wasComposing) {
        _clearMacShortcutTextEcho();
      } else if (_sent.isEmpty && _consumeMacShortcutTextEcho(committed)) {
        _resetEditingState();
        return;
      }

      _sendCommitted(committed);
      widget.onComposing(isComposing ? composing.textInside(text) : null);
      if (!isComposing && text.length > _maximumEditingLength) {
        _resetEditingState();
      }
      if (wasComposing && !isComposing) {
        if (defaultTargetPlatform == TargetPlatform.windows) {
          _armEnterReplayGuard();
        } else if (defaultTargetPlatform == TargetPlatform.macOS) {
          _macSubmitEcho = Stopwatch()..start();
        }
      } else if (!wasComposing && !isComposing && text != previousText) {
        _macSubmitEcho = null;
      }
      return;
    }

    // Get input after composing is done
    if (!_currentEditingState.composing.isCollapsed) {
      final text = _currentEditingState.text;
      final composingText = _currentEditingState.composing.textInside(text);
      widget.onComposing(composingText);
      return;
    }

    widget.onComposing(null);
    if (wasComposing) {
      // An IME composition commit must never be mistaken for a Command echo.
      _clearMacShortcutTextEcho();
    }

    var insertedText = '';
    final newText = _currentEditingState.text;
    if (newText.length < _initEditingState.text.length) {
      widget.onDelete();
    } else if (!wasComposing &&
        newText != previousText &&
        previousText.length >= _initEditingState.text.length &&
        newText.startsWith(previousText)) {
      // The platform still holds text we already consumed because the reset
      // pushed below had not landed when this update was produced. Emit only
      // the genuinely new suffix instead of replaying the whole buffer.
      insertedText = newText.substring(previousText.length);
      _forwardTextInputInsert(insertedText);
    } else {
      // A fresh value after the platform reset landed, an identical retype of
      // the previous text, an outright replacement, or a buffer that shrank
      // to a prefix of the stale consumed text (the reset landed and this is
      // new input, not a reset echo to swallow).
      insertedText = newText.substring(_initEditingState.text.length);
      _forwardTextInputInsert(insertedText);
    }

    // Reset editing state if composing is done
    if (_currentEditingState.composing.isCollapsed &&
        _currentEditingState.text != _initEditingState.text) {
      _connection!.setEditingState(_initEditingState);
    }

    // Windows can echo the Enter that closed the composer as a key event or
    // input action right after the commit lands. It belongs to the IME, so a
    // submit-shaped event within this window is swallowed; the next
    // deliberate Enter reaches the terminal normally.
    if (wasComposing && defaultTargetPlatform == TargetPlatform.windows) {
      _armEnterReplayGuard();
    }
  }

  void performSelector(String selectorName) {
    if (!_currentEditingState.composing.isCollapsed) return;
    widget.onSelector?.call(selectorName);
    _resetEditingState();
  }

  void performAction(TextInputAction action) {
    // print('performAction $action');
    if (action == TextInputAction.done || action == TextInputAction.newline) {
      // A submit-shaped action that arrives while the IME owns the text is
      // the candidate/commit key, not a terminal submission. On macOS a
      // recently handled Return or composition commit can echo as an action,
      // but an independent native action must still work.
      if (!_currentEditingState.composing.isCollapsed) {
        return;
      }
      if (defaultTargetPlatform == TargetPlatform.macOS) {
        final echo = _macSubmitEcho;
        _macSubmitEcho = null;
        if (echo != null && echo.elapsed < _macShortcutEchoGuard) {
          return;
        }
      }
      if (_suppressesReplayEnter(const KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.enter,
        logicalKey: LogicalKeyboardKey.enter,
        timeStamp: Duration.zero,
      ))) {
        return;
      }
    }
    widget.onAction(action);
    if (_keepsEditingText) {
      _resetEditingState();
    }
  }

  void _armEnterReplayGuard() {
    _suppressEnterTimer?.cancel();
    _suppressEnterTimer = Timer(_enterReplayGuard, () {
      _suppressEnterTimer = null;
    });
  }

  bool _suppressesReplayEnter(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.enter) {
      return false;
    }
    return _suppressEnterTimer != null;
  }

  void connectionClosed() {
    // The framework owns the native close; only release our local ownership
    // and reset state. Do not send a second platform clearClient.
    _closeInputConnectionIfNeeded(platformAlreadyClosed: true);
  }
}

/// Hands what the platform's text input does to a [CustomTextEditState],
/// until [detach]: after that every call does nothing and it holds
/// nothing of the terminal.
class _TerminalTextInputClient with TextInputClient {
  _TerminalTextInputClient(this._state);

  CustomTextEditState? _state;

  void detach() {
    _state = null;
  }

  @override
  TextEditingValue? get currentTextEditingValue =>
      _state?._currentEditingState ?? TextEditingValue.empty;

  @override
  AutofillScope? get currentAutofillScope => null;

  @override
  void updateEditingValue(TextEditingValue value) {
    _state?.updateEditingValue(value);
  }

  @override
  void performSelector(String selectorName) {
    _state?.performSelector(selectorName);
  }

  @override
  void performAction(TextInputAction action) {
    _state?.performAction(action);
  }

  @override
  void connectionClosed() {
    _state?.connectionClosed();
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}

  @override
  void insertTextPlaceholder(Size size) {}

  @override
  void removeTextPlaceholder() {}

  @override
  void showToolbar() {}
}
