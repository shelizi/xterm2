part of 'terminal.dart';

/// Portable, data-only snapshots of the same xterm core. This is NOT an
/// ANSI replay or a renderer-only screen dump. The format is versioned and
/// intentionally rejects unsupported external/semantic state and pending VT
/// sequences. Import into a fresh instance only; discard it on any failure.
const terminalPortableCheckpointVersion = 'xterm2-portable-v1';
const _checkpointMaxRows = 1024;
const _checkpointMaxCells = 160000;
const _checkpointMaxGeometry = 1024;

extension TerminalPortableCheckpoint on Terminal {
  /// Frozen worker terminal only. Returns null rather than approximating
  /// a state that cannot be restored faithfully. No UI callbacks run.
  Map<String, Object?>? exportPortableCheckpoint({int tailRows = 300}) {
    if (_isDisposed ||
        !_parser.isCheckpointBoundary ||
        _synchronizedUpdateMode ||
        _clipboardCaptureSelector != null ||
        _clipboardCaptureBuffer != null ||
        _clipboardCaptureOverflowed ||
        _hyperlinks.isNotEmpty ||
        _explicitHyperlinkIds.isNotEmpty ||
        _semanticPromptAnchors.isNotEmpty ||
        _semanticInputTerminatesAtLineFeed ||
        _semanticPromptState.content != TerminalSemanticPromptContent.output ||
        _semanticPromptState.lastCommandExitCode != null ||
        _semanticPromptState.aid != null ||
        _semanticPromptState.promptKind != null ||
        _semanticPromptState.clickMode != null ||
        _semanticPromptState.redraw != null ||
        _semanticPromptState.specialKey != null ||
        _semanticPromptState.commandLine != null ||
        _assignedColors.isNotEmpty ||
        _alternateTextColors.isNotEmpty ||
        cursor.hyperlinkId != 0 ||
        cursor.semanticAttrs != 0 ||
        maxLines < 1 ||
        maxLines > 40000 ||
        viewWidth < 1 ||
        viewWidth > _checkpointMaxGeometry ||
        viewHeight < 1 ||
        viewHeight > 512 ||
        tailRows < 1 ||
        tailRows > _checkpointMaxRows) return null;
    // Check even deferred history for unsupported IDs before offering an
    // initial screen. Do not discover a missing dictionary on a later page.
    for (final target in [mainBuffer, altBuffer]) {
      final saved = target.exportCheckpointState()[10] as List;
      if (saved[4] != 0 || saved[5] != 0) return null;
      for (var r = 0; r < target.lines.length; r++) {
        final line = target.lines[r];
        if (line.length > _checkpointMaxGeometry || line.anchors.isNotEmpty) {
          return null;
        }
        for (var c = 0; c < line.length; c++) {
          if ((line.getAttributes(c) &
                  (CellAttr.hyperlinkMask | CellAttr.semanticMask)) !=
              0) {
            return null;
          }
        }
      }
    }
    var start = max(0, mainBuffer.height - max(tailRows, viewHeight)).toInt();
    // Reflow is defined over complete logical lines.
    while (start > 0 && mainBuffer.lines[start].isWrapped) {
      start--;
    }
    try {
      return <String, Object?>{
        'version': terminalPortableCheckpointVersion,
        'geometry': [viewWidth, viewHeight, maxLines],
        'policy': [
          platform.index,
          reflowEnabled,
          reflowWithHiddenCursor,
          preserveOrphanCombiningMarks,
          windowsPtyMode,
          allowITerm2ClipboardCapture,
          allowKittyClipboard
        ],
        'mainTotal': mainBuffer.height,
        'mainStart': start,
        'main': _encodeCheckpointRows(mainBuffer, start, mainBuffer.height),
        'alt': _encodeCheckpointRows(altBuffer, 0, altBuffer.height),
        'mainState': mainBuffer.exportCheckpointState(),
        'altState': altBuffer.exportCheckpointState(),
        'activeAlt': isUsingAltBuffer,
        'cursor': [
          cursor.foreground,
          cursor.background,
          cursor.underlineColor,
          cursor.attrs,
          cursor.hyperlinkId,
          cursor.semanticAttrs
        ],
        'flags': [
          _insertMode,
          _sendReceiveMode,
          _keyboardActionMode,
          _lineFeedMode,
          _cursorKeysMode,
          _reverseDisplayMode,
          _originMode,
          _enableColumnMode,
          _slowScrollMode,
          _autoWrapMode,
          _autoRepeatMode,
          _reverseWrapMode,
          _reverseWrapExtendedMode,
          _cursorBlinkMode,
          _cursorVisibleMode,
          _appKeypadMode,
          _ignoreKeypadWithNumLockMode,
          _backarrowKeyMode,
          _reportFocusMode,
          _focused,
          _mouseShiftCaptureMode,
          _altBufferMouseScrollMode,
          _altEscPrefixMode,
          _altSendsEscapeMode,
          _bracketedPasteMode,
          _inBandSizeReportMode,
          _reportColorSchemeMode,
          _graphemeClusterMode,
          _leftRightMarginMode,
          _cursorLineHighlightMode,
          _attributeChangeExtentRectangular
        ],
        'integers': [
          _precedingCodepoint,
          _cellPixelWidth,
          _cellPixelHeight,
          _keyClickVolume,
          _marginBellVolume,
          _warningBellVolume,
          _lockKeyStyle,
          _terminalModeEmulation,
          _activeStatusDisplay,
          _statusLineType,
          _conformanceLevel,
          _conformanceControls,
          _protectedFieldsAttribute,
          _transmitTerminationCharacter,
          _lineTransmitTerminationCharacter,
          _preferredSupplementalSetSize,
          _kittyKeyboardMode,
          _modifyOtherKeysMode
        ],
        'enums': [
          _mouseMode.index,
          _mouseReportMode.index,
          _applicationCursorType?.index,
          _protectionMode.index
        ],
        'tabStops': _tabStops.exportCheckpoint(),
        'decModes': [
          for (final e in _savedDecModes.entries) ...[e.key, e.value]
        ],
        'kittyStack': List<int>.of(_kittyKeyboardModeStack),
        'titles': [
          _title,
          _iconTitle,
          _preferredSupplementalSetFinal,
          _lastMotionReport
        ],
        'titleStack': List<String?>.of(_titleStack),
        'titleModes': _titleModes.toList(),
        'indexedColors': _checkpointIntMap(_indexedColorOverrides),
        'specialColors': _checkpointIntMap(_specialColorOverrides),
        'auxColors': _checkpointIntMap(_auxiliaryDynamicColorOverrides),
        'colors': [
          _foregroundColorOverride,
          _backgroundColorOverride,
          _cursorColorOverride,
          _selectionColorOverride,
          _selectionForegroundColorOverride
        ],
      };
    } on FormatException {
      return null;
    }
  }

  /// Page from the same frozen parser, not from a changing live buffer.
  Map<String, Object?> exportPortableHistoryPage(int before,
      {int limit = 500}) {
    if (before < 1 || before > mainBuffer.height || limit < 1 || limit > 500) {
      throw const FormatException('Invalid checkpoint page cursor');
    }
    if (before < mainBuffer.height && mainBuffer.lines[before].isWrapped) {
      throw const FormatException('Checkpoint cursor splits a logical line');
    }
    var start = before;
    var cells = 0;
    while (start > 0 && before - start < limit) {
      final width = mainBuffer.lines[start - 1].length;
      if (cells + width > _checkpointMaxCells) break;
      cells += width;
      start--;
    }
    while (start > 0 && mainBuffer.lines[start].isWrapped) {
      // Prefer shrinking the page to expanding beyond bounded work.
      start++;
      if (start == before) {
        throw const FormatException('Logical line exceeds page budget');
      }
    }
    if (start == before) throw const FormatException('Empty checkpoint page');
    return {
      'version': terminalPortableCheckpointVersion,
      'start': start,
      'end': before,
      'rows': _encodeCheckpointRows(mainBuffer, start, before)
    };
  }

  /// Restore the newest screen and both buffers' exact VT state. Older
  /// rows are intentionally absent; callers can request and prepend them.
  /// No recorded escape sequence or application reply is executed here.
  void restorePortableCheckpoint(Map<String, Object?> data) {
    if (_isDisposed ||
        _parser.tokenEnd != 0 ||
        !_parser.isCheckpointBoundary ||
        data['version'] != terminalPortableCheckpointVersion) {
      throw const FormatException(
          'Unsupported or non-fresh terminal checkpoint');
    }
    final geometry = _checkpointList(data['geometry'], 3);
    final cols = _checkpointInt(geometry[0], 1, _checkpointMaxGeometry);
    final rows = _checkpointInt(geometry[1], 1, 512);
    if (geometry[2] != maxLines || maxLines > 40000) {
      throw const FormatException('Checkpoint scrollback policy mismatch');
    }
    final policy = _checkpointList(data['policy'], 7);
    final expected = [
      platform.index,
      reflowEnabled,
      reflowWithHiddenCursor,
      preserveOrphanCombiningMarks,
      windowsPtyMode,
      allowITerm2ClipboardCapture,
      allowKittyClipboard
    ];
    for (var i = 0; i < expected.length; i++) {
      if (policy[i] != expected[i])
        throw const FormatException('Checkpoint policy mismatch');
    }
    final total = _checkpointInt(data['mainTotal'], rows, max(maxLines, rows));
    final start = _checkpointInt(data['mainStart'], 0, total - rows);
    final main =
        decodePortableCheckpointRows(data['main'], maxRows: _checkpointMaxRows);
    final alt =
        decodePortableCheckpointRows(data['alt'], maxRows: _checkpointMaxRows);
    if (main.length != total - start ||
        main.length < rows ||
        alt.length < rows ||
        (start != 0 && main.first.isWrapped) ||
        main.skip(main.length - rows).any((line) => line.length < cols) ||
        alt.skip(alt.length - rows).any((line) => line.length < cols)) {
      throw const FormatException('Invalid checkpoint screen rows');
    }
    final flags = _checkpointList(data['flags'], 31);
    final ints = _checkpointList(data['integers'], 18);
    final enums = _checkpointList(data['enums'], 4);
    final style = _checkpointList(data['cursor'], 6);
    if (style[4] != 0 || style[5] != 0)
      throw const FormatException('Unsupported cursor IDs');
    if (flags.any((v) => v is! bool))
      throw const FormatException('Invalid checkpoint flags');
    _insertMode = flags[0] as bool;
    _sendReceiveMode = flags[1] as bool;
    _keyboardActionMode = flags[2] as bool;
    _lineFeedMode = flags[3] as bool;
    _cursorKeysMode = flags[4] as bool;
    _reverseDisplayMode = flags[5] as bool;
    _originMode = flags[6] as bool;
    _enableColumnMode = flags[7] as bool;
    _slowScrollMode = flags[8] as bool;
    _autoWrapMode = flags[9] as bool;
    _autoRepeatMode = flags[10] as bool;
    _reverseWrapMode = flags[11] as bool;
    _reverseWrapExtendedMode = flags[12] as bool;
    _cursorBlinkMode = flags[13] as bool;
    _cursorVisibleMode = flags[14] as bool;
    _appKeypadMode = flags[15] as bool;
    _ignoreKeypadWithNumLockMode = flags[16] as bool;
    _backarrowKeyMode = flags[17] as bool;
    _reportFocusMode = flags[18] as bool;
    _focused = flags[19] as bool;
    _mouseShiftCaptureMode = flags[20] as bool;
    _altBufferMouseScrollMode = flags[21] as bool;
    _altEscPrefixMode = flags[22] as bool;
    _altSendsEscapeMode = flags[23] as bool;
    _bracketedPasteMode = flags[24] as bool;
    _inBandSizeReportMode = flags[25] as bool;
    _reportColorSchemeMode = flags[26] as bool;
    _graphemeClusterMode = flags[27] as bool;
    _leftRightMarginMode = flags[28] as bool;
    _cursorLineHighlightMode = flags[29] as bool;
    _attributeChangeExtentRectangular = flags[30] as bool;
    _precedingCodepoint = _checkpointInt(ints[0], 0, 0x10ffff);
    _cellPixelWidth = _checkpointInt(ints[1], 0, 0x7fffffff);
    _cellPixelHeight = _checkpointInt(ints[2], 0, 0x7fffffff);
    _keyClickVolume = _checkpointInt(ints[3], 0, 0x7fffffff);
    _marginBellVolume = _checkpointInt(ints[4], 0, 0x7fffffff);
    _warningBellVolume = _checkpointInt(ints[5], 0, 0x7fffffff);
    _lockKeyStyle = _checkpointInt(ints[6], 0, 0x7fffffff);
    _terminalModeEmulation = _checkpointInt(ints[7], 0, 0x7fffffff);
    _activeStatusDisplay = _checkpointInt(ints[8], 0, 0x7fffffff);
    _statusLineType = _checkpointInt(ints[9], 0, 0x7fffffff);
    _conformanceLevel = _checkpointInt(ints[10], 0, 0x7fffffff);
    _conformanceControls = _checkpointInt(ints[11], 0, 0x7fffffff);
    _protectedFieldsAttribute = _checkpointInt(ints[12], 0, 0x7fffffff);
    _transmitTerminationCharacter = _checkpointInt(ints[13], 0, 0x7fffffff);
    _lineTransmitTerminationCharacter = _checkpointInt(ints[14], 0, 0x7fffffff);
    _preferredSupplementalSetSize = _checkpointInt(ints[15], 0, 0x7fffffff);
    _kittyKeyboardMode = _checkpointInt(ints[16], 0, 31);
    _modifyOtherKeysMode = _checkpointInt(ints[17], 0, 0x7fffffff);
    _mouseMode = MouseMode
        .values[_checkpointInt(enums[0], 0, MouseMode.values.length - 1)];
    _mouseReportMode = MouseReportMode
        .values[_checkpointInt(enums[1], 0, MouseReportMode.values.length - 1)];
    _applicationCursorType = enums[2] == null
        ? null
        : TerminalCursorType.values[
            _checkpointInt(enums[2], 0, TerminalCursorType.values.length - 1)];
    _protectionMode = _ProtectionMode
        .values[_checkpointInt(enums[3], 0, _ProtectionMode.values.length - 1)];
    _cursorStyle
      ..foreground = _checkpointColor(style[0])
      ..background = _checkpointColor(style[1])
      ..underlineColor = _checkpointColor(style[2])
      ..attrs = _checkpointInt(style[3], 0, 0xffff)
      ..hyperlinkId = 0
      ..semanticAttrs = 0;
    _viewWidth = cols;
    _viewHeight = rows;
    for (final (target, lines, state) in [
      (mainBuffer, main, data['mainState']),
      (altBuffer, alt, data['altState']),
    ]) {
      target.lines.maxLength = max(maxLines, rows);
      target.lines.replaceWith(lines);
      target.restoreCheckpointState(_checkpointList(state, 12));
    }
    _buffer = _checkpointBool(data['activeAlt']) ? _altBuffer : _mainBuffer;
    _tabStops.restoreCheckpoint(_checkpointList(data['tabStops'], 2));
    final modes = _checkpointBoundedList(data['decModes'], 8192);
    if (modes.length.isOdd)
      throw const FormatException('Invalid saved DEC modes');
    _savedDecModes.clear();
    for (var i = 0; i < modes.length; i += 2) {
      _savedDecModes[_checkpointInt(modes[i], 0, 65535)] =
          _checkpointBool(modes[i + 1]);
    }
    _kittyKeyboardModeStack
      ..clear()
      ..addAll(_checkpointBoundedList(
              data['kittyStack'], Terminal._maxKittyKeyboardModeStackDepth)
          .map((v) => _checkpointInt(v, 0, 31)));
    final titles = _checkpointList(data['titles'], 4);
    _title = _checkpointString(titles[0]);
    _iconTitle = _checkpointString(titles[1]);
    _preferredSupplementalSetFinal = _checkpointString(titles[2]) ??
        (throw const FormatException('Invalid supplemental charset'));
    _lastMotionReport = _checkpointString(titles[3]);
    _titleStack
      ..clear()
      ..addAll(_checkpointBoundedList(
              data['titleStack'], Terminal._maxTitleStackDepth)
          .map(_checkpointString));
    _titleModes
      ..clear()
      ..addAll(_checkpointBoundedList(data['titleModes'], 128)
          .map((v) => _checkpointInt(v, 0, 65535)));
    _restoreCheckpointColorMap(
        _indexedColorOverrides, data['indexedColors'], 255);
    _restoreCheckpointColorMap(
        _specialColorOverrides, data['specialColors'], 65535);
    _restoreCheckpointColorMap(
        _auxiliaryDynamicColorOverrides, data['auxColors'], 65535);
    final colors = _checkpointList(data['colors'], 5)
        .map((v) => v == null ? null : _checkpointInt(v, 0, 0xffffff))
        .toList();
    _foregroundColorOverride = colors[0];
    _backgroundColorOverride = colors[1];
    _cursorColorOverride = colors[2];
    _selectionColorOverride = colors[3];
    _selectionForegroundColorOverride = colors[4];
    _colorRevision++;
  }
}

List<Object?> _checkpointList(Object? v, int n) {
  if (v is! List || v.length != n)
    throw const FormatException('Invalid checkpoint field length');
  return v.cast<Object?>();
}

List<Object?> _checkpointBoundedList(Object? v, int n) {
  if (v is! List || v.length > n)
    throw const FormatException('Oversized checkpoint field');
  return v.cast<Object?>();
}

int _checkpointInt(Object? v, int min, int max) {
  if (v is! int || v < min || v > max)
    throw const FormatException('Invalid checkpoint integer');
  return v;
}

bool _checkpointBool(Object? v) {
  if (v is! bool) throw const FormatException('Invalid checkpoint flag');
  return v;
}

String? _checkpointString(Object? v) {
  if (v == null) return null;
  if (v is! String || v.length > 8192)
    throw const FormatException('Invalid checkpoint string');
  return v;
}

int _checkpointColor(Object? value) {
  final v = _checkpointInt(value, 0, 0xffffffff);
  final type = v & CellColor.typeMask;
  final color = v & CellColor.valueMask;
  if ((v & ~(CellColor.typeMask | CellColor.valueMask)) != 0 ||
      (type == CellColor.named && color > 15) ||
      (type == CellColor.palette && color > 255)) {
    throw const FormatException('Invalid checkpoint color');
  }
  return v;
}

List<int> _checkpointIntMap(Map<int, int> values) => [
      for (final e in values.entries) ...[e.key, e.value]
    ];
void _restoreCheckpointColorMap(Map<int, int> target, Object? raw, int maxKey) {
  final fields = _checkpointBoundedList(raw, 8192);
  if (fields.length.isOdd)
    throw const FormatException('Invalid checkpoint colors');
  target.clear();
  for (var i = 0; i < fields.length; i += 2) {
    target[_checkpointInt(fields[i], 0, maxKey)] =
        _checkpointInt(fields[i + 1], 0, 0xffffff);
  }
}

/// Cells are packed little-endian, with zero trailing cells omitted. The
/// logical row length is separate from the physical allocation. No code,
/// terminal output or external callback is encoded by this format.
List<Object?> _encodeCheckpointRows(Buffer buffer, int start, int end) {
  if (end - start > _checkpointMaxRows)
    throw const FormatException('Too many checkpoint rows');
  var cells = 0;
  final result = <Object?>[];
  for (var r = start; r < end; r++) {
    final row = buffer.lines[r];
    cells += row.length;
    if (cells > _checkpointMaxCells || row.length > _checkpointMaxGeometry) {
      throw const FormatException('Too many checkpoint cells');
    }
    var used = row.length;
    while (used > 0) {
      final c = used - 1;
      if (row.getContent(c) != 0 ||
          row.getForeground(c) != 0 ||
          row.getBackground(c) != 0 ||
          row.getAttributes(c) != 0 ||
          row.getUnderlineColor(c) != 0 ||
          row.getCombiningCharacters(c) != null) break;
      used--;
    }
    final bytes = ByteData(used * 20);
    final combining = <Object?>[];
    for (var c = 0; c < used; c++) {
      final attr = row.getAttributes(c);
      if ((attr & (CellAttr.hyperlinkMask | CellAttr.semanticMask)) != 0) {
        throw const FormatException('Unsupported checkpoint cell IDs');
      }
      bytes.setUint32(c * 20, row.getForeground(c), Endian.little);
      bytes.setUint32(c * 20 + 4, row.getBackground(c), Endian.little);
      bytes.setUint32(c * 20 + 8, attr, Endian.little);
      bytes.setUint32(c * 20 + 12, row.getUnderlineColor(c), Endian.little);
      bytes.setUint32(c * 20 + 16, row.getContent(c), Endian.little);
      final suffix = row.getCombiningCharacters(c);
      if (suffix != null) combining.addAll([c, suffix]);
    }
    result.add([
      row.length,
      row.isWrapped,
      base64.encode(bytes.buffer.asUint8List()),
      combining
    ]);
  }
  return result;
}

/// Decode bounded rows independently of the live parser. Callers must
/// validate frozen-window identity and order before prepending these rows.
List<BufferLine> decodePortableCheckpointRows(Object? raw,
    {int maxRows = 500}) {
  if (maxRows < 1 || maxRows > _checkpointMaxRows)
    throw ArgumentError('Invalid row limit');
  final fields = _checkpointBoundedList(raw, maxRows);
  var cells = 0;
  final result = <BufferLine>[];
  for (final item in fields) {
    final row = _checkpointList(item, 4);
    final length = _checkpointInt(row[0], 0, _checkpointMaxGeometry);
    cells += length;
    if (cells > _checkpointMaxCells)
      throw const FormatException('Checkpoint cell budget exceeded');
    final wrapped = _checkpointBool(row[1]);
    final encoded = row[2];
    if (encoded is! String || encoded.length > ((length * 20 + 2) ~/ 3) * 4) {
      throw const FormatException('Oversized checkpoint cells');
    }
    final rawBytes = base64.decode(encoded);
    if (rawBytes.length % 20 != 0 || rawBytes.length > length * 20) {
      throw const FormatException('Invalid checkpoint cell length');
    }
    final bytes = ByteData.sublistView(rawBytes);
    final used = rawBytes.length ~/ 20;
    final line = BufferLine(length, isWrapped: wrapped);
    for (var c = 0; c < used; c++) {
      final off = c * 20;
      final attr = bytes.getUint32(off + 8, Endian.little);
      final content = bytes.getUint32(off + 16, Endian.little);
      final point = content & CellContent.codepointMask;
      if (attr > 0xffff ||
          content >> CellContent.widthShift > 2 ||
          point > 0x10ffff ||
          (content & (1 << 21)) != 0) {
        throw const FormatException('Invalid checkpoint cell');
      }
      line.setCellData(
          c,
          CellData(
              foreground: _checkpointColor(bytes.getUint32(off, Endian.little)),
              background:
                  _checkpointColor(bytes.getUint32(off + 4, Endian.little)),
              flags: attr,
              underlineColor:
                  _checkpointColor(bytes.getUint32(off + 12, Endian.little)),
              content: content));
    }
    final combining = _checkpointBoundedList(row[3], used * 2);
    if (combining.length.isOdd)
      throw const FormatException('Invalid combining list');
    final seen = <int>{};
    for (var i = 0; i < combining.length; i += 2) {
      final index = _checkpointInt(combining[i], 0, used - 1);
      final text = combining[i + 1];
      if (text is! String ||
          text.isEmpty ||
          text.length > 32 ||
          text.runes.length > 16 ||
          !seen.add(index) ||
          line.getCodePoint(index) == 0) {
        throw const FormatException('Invalid combining sequence');
      }
      for (final cp in text.runes) {
        line.addCombiningCharacter(index, cp);
      }
    }
    // Compaction changes the logical line length in this core. Preserve
    // the original length, especially for live blank viewport cells.
    result.add(line);
  }
  return result;
}
