import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/browser_settings.dart';
import '../models/browser_state.dart';
import '../services/android_browser_channel.dart';
import '../services/download_service.dart';
import 'compact_browser_page.dart';

/// Hosts several [CompactBrowserPage]s at once. A tab that was not used for
/// [sleepAfter] goes to sleep: its WebView is released and only its address,
/// title and icon are kept. Opening it again loads the page from its address.
class BrowserTabsShell extends StatefulWidget {
  const BrowserTabsShell({
    super.key,
    this.androidChannel,
    this.downloadService = const DownloadService(),
    this.sleepAfter = const Duration(minutes: 5),
  });

  final AndroidBrowserChannel? androidChannel;
  final DownloadService downloadService;
  final Duration sleepAfter;

  static const tabsKey = 'open_tabs_v1';
  static const activeTabKey = 'active_tab_v1';
  static const maxTabs = 30;
  static const maxSavedIconBytes = 24 * 1024;

  @override
  State<BrowserTabsShell> createState() => _BrowserTabsShellState();
}

class _BrowserTab {
  _BrowserTab({
    required this.id,
    required BrowserState initial,
    Uint8List? icon,
  })  : initialState = initial,
        state = ValueNotifier<BrowserState>(initial),
        favicon = ValueNotifier<Uint8List?>(icon),
        lastActive = DateTime.now();

  final int id;

  /// The state a new page for this tab starts from (updated on sleep).
  BrowserState initialState;
  final ValueNotifier<BrowserState> state;
  final ValueNotifier<Uint8List?> favicon;
  DateTime lastActive;

  /// False while the tab sleeps: no WebView exists for it.
  bool materialized = false;

  void dispose() {
    state.dispose();
    favicon.dispose();
  }
}

class _BrowserTabsShellState extends State<BrowserTabsShell> {
  late final AndroidBrowserChannel _androidChannel;
  final List<_BrowserTab> _tabs = <_BrowserTab>[];
  int _activeIndex = 0;
  int _nextId = 0;
  bool _ready = false;
  SharedPreferences? _preferences;
  Timer? _saveTimer;
  Timer? _sleepTimer;

  static final String _homeUrl = const BrowserSettings.defaults().homeUrl;

  @override
  void initState() {
    super.initState();
    _androidChannel = widget.androidChannel ?? AndroidBrowserChannel();
    _androidChannel.setOpenUrlHandler(_openIncomingUrl);
    _sleepTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => _sleepIdleTabs(),
    );
    unawaited(_initialize());
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    _sleepTimer?.cancel();
    for (final tab in _tabs) {
      tab.dispose();
    }
    super.dispose();
  }

  _BrowserTab get _activeTab => _tabs[_activeIndex];

  void _disposeLater(_BrowserTab tab) {
    // Dispose after the frame so any listeners (the tabs sheet) detach first.
    WidgetsBinding.instance.addPostFrameCallback((_) => tab.dispose());
  }

  Future<void> _initialize() async {
    SharedPreferences? preferences;
    try {
      preferences = await SharedPreferences.getInstance();
    } catch (_) {
      preferences = null;
    }
    final restored = _loadSavedTabs(preferences);
    final savedActive = preferences?.getInt(BrowserTabsShell.activeTabKey) ?? 0;

    String? initialUrl;
    try {
      initialUrl = await _androidChannel.getInitialUrl();
    } catch (_) {
      initialUrl = null;
    }
    if (!mounted) {
      return;
    }

    setState(() {
      _preferences = preferences;
      _tabs.addAll(restored);
      if (_tabs.isEmpty) {
        _tabs.add(_createTab(_homeUrl));
      }
      _activeIndex = savedActive.clamp(0, _tabs.length - 1);
      if (initialUrl != null && initialUrl.isNotEmpty) {
        _insertTab(initialUrl, background: false);
      }
      _activeTab
        ..materialized = true
        ..lastActive = DateTime.now();
      _ready = true;
    });
    _scheduleSave();
  }

  List<_BrowserTab> _loadSavedTabs(SharedPreferences? preferences) {
    final raw = preferences?.getString(BrowserTabsShell.tabsKey);
    if (raw == null || raw.isEmpty) {
      return <_BrowserTab>[];
    }
    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      final tabs = <_BrowserTab>[];
      for (final item in decoded.take(BrowserTabsShell.maxTabs)) {
        String url;
        String title = 'Net Flow';
        Uint8List? icon;
        if (item is Map) {
          url = (item['url'] ?? '').toString().trim();
          title = (item['title'] ?? 'Net Flow').toString();
          final iconText = item['icon'];
          if (iconText is String && iconText.isNotEmpty) {
            try {
              icon = base64Decode(iconText);
            } catch (_) {
              icon = null;
            }
          }
        } else {
          url = item.toString().trim();
        }
        if (url.isEmpty) {
          continue;
        }
        tabs.add(_createTab(url, title: title, icon: icon));
      }
      return tabs;
    } catch (_) {
      return <_BrowserTab>[];
    }
  }

  _BrowserTab _createTab(String url, {String title = 'Net Flow', Uint8List? icon}) {
    return _BrowserTab(
      id: _nextId++,
      initial: BrowserState(currentUrl: url, title: title),
      icon: icon,
    );
  }

  bool _isHome(String url) => url == _homeUrl;

  void _dropOldestIfFull() {
    if (_tabs.length < BrowserTabsShell.maxTabs) {
      return;
    }
    final dropIndex = _activeIndex == 0 ? 1 : 0;
    _disposeLater(_tabs.removeAt(dropIndex));
    if (dropIndex < _activeIndex) {
      _activeIndex--;
    }
  }

  /// Opens [url] in a new tab right after the current one. A foreground open
  /// reuses the current tab when it is an empty home page. Must run inside
  /// setState. Returns the new tab.
  _BrowserTab _insertTab(String url, {required bool background}) {
    final fresh = _createTab(url)
      ..materialized = true
      ..lastActive = DateTime.now();
    if (!background &&
        _tabs.isNotEmpty &&
        _isHome(_activeTab.state.value.currentUrl)) {
      _disposeLater(_activeTab);
      _tabs[_activeIndex] = fresh;
      return fresh;
    }
    _dropOldestIfFull();
    final insertAt = _tabs.isEmpty ? 0 : _activeIndex + 1;
    _tabs.insert(insertAt, fresh);
    if (!background || _tabs.length == 1) {
      _markLeaving();
      _activeIndex = insertAt;
    }
    return fresh;
  }

  /// The tab being left keeps its last-used time from this moment.
  void _markLeaving() {
    if (_tabs.isNotEmpty && _activeIndex < _tabs.length) {
      _activeTab.lastActive = DateTime.now();
    }
  }

  Future<void> _openIncomingUrl(String url) async {
    if (!mounted || !_ready) {
      return;
    }
    setState(() => _insertTab(url, background: false));
    _scheduleSave();
  }

  void _openInNewTab(String url) {
    if (!mounted) {
      return;
    }
    setState(() => _insertTab(url, background: false));
    _scheduleSave();
  }

  VoidCallback _openInBackgroundTab(String url) {
    late _BrowserTab created;
    setState(() {
      created = _insertTab(url, background: true);
    });
    _scheduleSave();
    return () {
      if (!mounted) {
        return;
      }
      final index = _tabs.indexOf(created);
      if (index >= 0) {
        _selectTab(index);
      }
    };
  }

  void _newHomeTab() {
    setState(() {
      _dropOldestIfFull();
      _markLeaving();
      _tabs.add(_createTab(_homeUrl)
        ..materialized = true
        ..lastActive = DateTime.now());
      _activeIndex = _tabs.length - 1;
    });
    _scheduleSave();
  }

  void _selectTab(int index) {
    if (index < 0 || index >= _tabs.length) {
      return;
    }
    setState(() {
      if (index != _activeIndex) {
        _markLeaving();
      }
      _activeIndex = index;
      _activeTab
        ..materialized = true
        ..lastActive = DateTime.now();
    });
    _scheduleSave();
  }

  void _closeTab(int index) {
    if (index < 0 || index >= _tabs.length) {
      return;
    }
    setState(() {
      _disposeLater(_tabs.removeAt(index));
      if (_tabs.isEmpty) {
        _tabs.add(_createTab(_homeUrl));
        _activeIndex = 0;
      } else if (index < _activeIndex) {
        _activeIndex--;
      } else if (_activeIndex >= _tabs.length) {
        _activeIndex = _tabs.length - 1;
      }
      _activeTab
        ..materialized = true
        ..lastActive = DateTime.now();
    });
    _scheduleSave();
  }

  void _closeAllTabs() {
    setState(() {
      for (final tab in _tabs) {
        _disposeLater(tab);
      }
      _tabs
        ..clear()
        ..add(_createTab(_homeUrl)
          ..materialized = true
          ..lastActive = DateTime.now());
      _activeIndex = 0;
    });
    _scheduleSave();
  }

  /// Releases the WebViews of tabs that were not used for a while.
  void _sleepIdleTabs() {
    if (!mounted || !_ready) {
      return;
    }
    final now = DateTime.now();
    var changed = false;
    for (var i = 0; i < _tabs.length; i++) {
      final tab = _tabs[i];
      if (i == _activeIndex || !tab.materialized) {
        continue;
      }
      if (now.difference(tab.lastActive) < widget.sleepAfter) {
        continue;
      }
      final last = tab.state.value;
      tab.initialState = BrowserState(
        currentUrl: last.currentUrl,
        title: last.title,
      );
      tab.materialized = false;
      changed = true;
    }
    if (changed) {
      setState(() {});
    }
  }

  String _hostOf(String url) => Uri.tryParse(url)?.host ?? '';

  void _onTabStateChanged(_BrowserTab tab, BrowserState state) {
    if (!_tabs.contains(tab)) {
      return;
    }
    final previous = tab.state.value;
    tab.state.value = state;
    if (_hostOf(previous.currentUrl) != _hostOf(state.currentUrl)) {
      // A different site: its icon will arrive from the WebView.
      tab.favicon.value = null;
    }
    if (tab == _activeTab) {
      tab.lastActive = DateTime.now();
    }
    if (previous.currentUrl != state.currentUrl ||
        previous.title != state.title) {
      _scheduleSave();
    }
  }

  void _onTabFavicon(_BrowserTab tab, Uint8List icon) {
    if (!_tabs.contains(tab) || icon.isEmpty) {
      return;
    }
    tab.favicon.value = icon;
    _scheduleSave();
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 800), _saveTabs);
  }

  Future<void> _saveTabs() async {
    final preferences = _preferences;
    if (preferences == null || _tabs.isEmpty) {
      return;
    }
    final entries = <Map<String, String>>[];
    for (final tab in _tabs) {
      final state = tab.state.value;
      if (state.currentUrl.isEmpty || state.currentUrl == 'about:blank') {
        continue;
      }
      final icon = tab.favicon.value;
      entries.add(<String, String>{
        'url': state.currentUrl,
        'title': state.title,
        if (icon != null && icon.length <= BrowserTabsShell.maxSavedIconBytes)
          'icon': base64Encode(icon),
      });
    }
    try {
      await preferences.setString(BrowserTabsShell.tabsKey, jsonEncode(entries));
      await preferences.setInt(BrowserTabsShell.activeTabKey, _activeIndex);
    } catch (_) {
      // Saving tabs is best effort only.
    }
  }

  Future<void> _showTabsSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            return _TabsSheet(
              tabs: List<_BrowserTab>.of(_tabs),
              activeIndex: _activeIndex,
              homeUrl: _homeUrl,
              onSelect: (index) {
                Navigator.of(sheetContext).pop();
                _selectTab(index);
              },
              onClose: (index) {
                final wasLast = _tabs.length == 1;
                _closeTab(index);
                if (wasLast) {
                  Navigator.of(sheetContext).pop();
                } else {
                  setSheetState(() {});
                }
              },
              onNewTab: () {
                Navigator.of(sheetContext).pop();
                _newHomeTab();
              },
              onCloseAll: () {
                Navigator.of(sheetContext).pop();
                _closeAllTabs();
              },
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) {
      return Scaffold(
        backgroundColor: Theme.of(context).colorScheme.surface,
      );
    }
    return IndexedStack(
      index: _activeIndex,
      sizing: StackFit.expand,
      children: [
        for (var i = 0; i < _tabs.length; i++)
          KeyedSubtree(
            key: ValueKey<int>(_tabs[i].id),
            child: _tabs[i].materialized
                ? _buildPage(_tabs[i], i == _activeIndex)
                : const SizedBox.shrink(),
          ),
      ],
    );
  }

  Widget _buildPage(_BrowserTab tab, bool isActive) {
    return TickerMode(
      enabled: isActive,
      child: CompactBrowserPage(
        androidChannel: _androidChannel,
        downloadService: widget.downloadService,
        initialState: tab.initialState,
        handleAndroidIntents: false,
        isActive: isActive,
        tabCount: _tabs.length,
        onShowTabs: _showTabsSheet,
        onOpenInNewTab: _openInNewTab,
        onOpenInBackgroundTab: _openInBackgroundTab,
        onStateChanged: (state) => _onTabStateChanged(tab, state),
        onFaviconChanged: (icon) => _onTabFavicon(tab, icon),
      ),
    );
  }
}

class _TabIcon extends StatelessWidget {
  const _TabIcon({required this.tab, required this.isHome});

  final _BrowserTab tab;
  final bool isHome;

  @override
  Widget build(BuildContext context) {
    if (isHome) {
      return const Icon(Icons.home_outlined, size: 22);
    }
    return ValueListenableBuilder<Uint8List?>(
      valueListenable: tab.favicon,
      builder: (context, icon, _) {
        if (icon == null || icon.isEmpty) {
          return const Icon(Icons.public, size: 22);
        }
        return ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: Image.memory(
            icon,
            width: 22,
            height: 22,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            errorBuilder: (_, __, ___) => const Icon(Icons.public, size: 22),
          ),
        );
      },
    );
  }
}

class _TabsSheet extends StatelessWidget {
  const _TabsSheet({
    required this.tabs,
    required this.activeIndex,
    required this.homeUrl,
    required this.onSelect,
    required this.onClose,
    required this.onNewTab,
    required this.onCloseAll,
  });

  final List<_BrowserTab> tabs;
  final int activeIndex;
  final String homeUrl;
  final ValueChanged<int> onSelect;
  final ValueChanged<int> onClose;
  final VoidCallback onNewTab;
  final VoidCallback onCloseAll;

  String _hostFor(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) {
      return url;
    }
    return uri.host.replaceFirst('www.', '');
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final maxHeight = MediaQuery.of(context).size.height * 0.75;

    return Directionality(
      textDirection: TextDirection.rtl,
      child: SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'כרטיסיות פתוחות (${tabs.length})',
                        style: textTheme.titleMedium,
                      ),
                    ),
                    if (tabs.length > 1)
                      TextButton(
                        key: const Key('browser-tabs-close-all'),
                        onPressed: onCloseAll,
                        child: const Text('סגור הכל'),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: tabs.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 6),
                    itemBuilder: (context, index) {
                      final tab = tabs[index];
                      final selected = index == activeIndex;
                      final sleeping = !selected && !tab.materialized;
                      return ValueListenableBuilder<BrowserState>(
                        valueListenable: tab.state,
                        builder: (context, state, _) {
                          final isHome = state.currentUrl == homeUrl;
                          final title = isHome
                              ? 'דף הבית'
                              : (state.title.isEmpty ||
                                      state.title == 'Net Flow'
                                  ? _hostFor(state.currentUrl)
                                  : state.title);
                          final host =
                              isHome ? 'Net Flow' : _hostFor(state.currentUrl);
                          return Opacity(
                            opacity: sleeping ? 0.7 : 1,
                            child: Material(
                              color: selected
                                  ? colorScheme.primaryContainer
                                  : colorScheme.surfaceContainerHighest
                                      .withValues(alpha: 0.6),
                              borderRadius: BorderRadius.circular(10),
                              child: ListTile(
                                key: Key('browser-tab-item-$index'),
                                dense: true,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                leading: _TabIcon(tab: tab, isHome: isHome),
                                title: Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Row(
                                  children: [
                                    if (sleeping) ...[
                                      Icon(
                                        Icons.bedtime_outlined,
                                        size: 13,
                                        color: colorScheme.onSurfaceVariant,
                                      ),
                                      const SizedBox(width: 3),
                                      const Text('רדומה · '),
                                    ],
                                    Flexible(
                                      child: Text(
                                        host,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        textDirection: TextDirection.ltr,
                                      ),
                                    ),
                                  ],
                                ),
                                trailing: IconButton(
                                  key: Key('browser-tab-close-$index'),
                                  tooltip: 'סגור כרטיסייה',
                                  icon: const Icon(Icons.close, size: 20),
                                  onPressed: () => onClose(index),
                                ),
                                onTap: () => onSelect(index),
                              ),
                            ),
                          );
                        },
                      );
                    },
                  ),
                ),
                const SizedBox(height: 10),
                FilledButton.icon(
                  key: const Key('browser-tabs-new'),
                  icon: const Icon(Icons.add),
                  label: const Text('כרטיסייה חדשה'),
                  onPressed: onNewTab,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
