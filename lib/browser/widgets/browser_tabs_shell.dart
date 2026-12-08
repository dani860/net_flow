import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/browser_settings.dart';
import '../models/browser_state.dart';
import '../services/android_browser_channel.dart';
import '../services/download_service.dart';
import 'compact_browser_page.dart';

/// Hosts several [CompactBrowserPage]s at once. Every tab keeps its own
/// WebView alive (history, scroll position, form state) while another tab
/// is shown, so the user can switch between pages freely.
class BrowserTabsShell extends StatefulWidget {
  const BrowserTabsShell({
    super.key,
    this.androidChannel,
    this.downloadService = const DownloadService(),
  });

  final AndroidBrowserChannel? androidChannel;
  final DownloadService downloadService;

  static const tabsKey = 'open_tabs_v1';
  static const activeTabKey = 'active_tab_v1';
  static const maxTabs = 30;

  @override
  State<BrowserTabsShell> createState() => _BrowserTabsShellState();
}

class _BrowserTab {
  _BrowserTab({required this.id, required BrowserState initial})
      : initialState = initial,
        state = ValueNotifier<BrowserState>(initial);

  final int id;
  final BrowserState initialState;
  final ValueNotifier<BrowserState> state;

  /// A restored tab only creates its WebView once the user opens it.
  bool materialized = false;
}

class _BrowserTabsShellState extends State<BrowserTabsShell> {
  late final AndroidBrowserChannel _androidChannel;
  final List<_BrowserTab> _tabs = <_BrowserTab>[];
  int _activeIndex = 0;
  int _nextId = 0;
  bool _ready = false;
  SharedPreferences? _preferences;
  Timer? _saveTimer;

  static final String _homeUrl = const BrowserSettings.defaults().homeUrl;

  @override
  void initState() {
    super.initState();
    _androidChannel = widget.androidChannel ?? AndroidBrowserChannel();
    _androidChannel.setOpenUrlHandler(_openIncomingUrl);
    unawaited(_initialize());
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    for (final tab in _tabs) {
      tab.state.dispose();
    }
    super.dispose();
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
      for (final url in restored) {
        _tabs.add(_createTab(url));
      }
      if (_tabs.isEmpty) {
        _tabs.add(_createTab(_homeUrl));
      }
      _activeIndex = savedActive.clamp(0, _tabs.length - 1);
      if (initialUrl != null && initialUrl.isNotEmpty) {
        _insertTabWithUrl(initialUrl);
      }
      _tabs[_activeIndex].materialized = true;
      _ready = true;
    });
    _scheduleSave();
  }

  List<String> _loadSavedTabs(SharedPreferences? preferences) {
    final raw = preferences?.getString(BrowserTabsShell.tabsKey);
    if (raw == null || raw.isEmpty) {
      return <String>[];
    }
    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      return decoded
          .map((item) => item.toString().trim())
          .where((item) => item.isNotEmpty)
          .take(BrowserTabsShell.maxTabs)
          .toList(growable: false);
    } catch (_) {
      return <String>[];
    }
  }

  _BrowserTab _createTab(String url) {
    return _BrowserTab(
      id: _nextId++,
      initial: BrowserState(currentUrl: url),
    );
  }

  bool _isHome(String url) => url == _homeUrl;

  /// Opens [url] in a new tab right after the current one, or reuses the
  /// current tab when it is an empty home page. Must run inside setState.
  void _insertTabWithUrl(String url) {
    final current = _tabs.isEmpty ? null : _tabs[_activeIndex];
    final fresh = _createTab(url)..materialized = true;
    if (current != null && _isHome(current.state.value.currentUrl)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        current.state.dispose();
      });
      _tabs[_activeIndex] = fresh;
      return;
    }
    if (_tabs.length >= BrowserTabsShell.maxTabs) {
      // Too many tabs: drop the oldest tab that is not the current one.
      final dropIndex = _activeIndex == 0 ? 1 : 0;
      final dropped = _tabs.removeAt(dropIndex);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        dropped.state.dispose();
      });
      if (dropIndex < _activeIndex) {
        _activeIndex--;
      }
    }
    final insertAt = _tabs.isEmpty ? 0 : _activeIndex + 1;
    _tabs.insert(insertAt, fresh);
    _activeIndex = insertAt;
  }

  Future<void> _openIncomingUrl(String url) async {
    if (!mounted || !_ready) {
      return;
    }
    setState(() => _insertTabWithUrl(url));
    _scheduleSave();
  }

  void _openInNewTab(String url) {
    if (!mounted) {
      return;
    }
    setState(() => _insertTabWithUrl(url));
    _scheduleSave();
  }

  void _newHomeTab() {
    setState(() {
      final fresh = _createTab(_homeUrl)..materialized = true;
      if (_tabs.length >= BrowserTabsShell.maxTabs) {
        final dropIndex = _activeIndex == 0 ? 1 : 0;
        final dropped = _tabs.removeAt(dropIndex);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        dropped.state.dispose();
      });
        if (dropIndex < _activeIndex) {
          _activeIndex--;
        }
      }
      _tabs.add(fresh);
      _activeIndex = _tabs.length - 1;
    });
    _scheduleSave();
  }

  void _selectTab(int index) {
    if (index < 0 || index >= _tabs.length) {
      return;
    }
    setState(() {
      _activeIndex = index;
      _tabs[index].materialized = true;
    });
    _scheduleSave();
  }

  void _closeTab(int index) {
    if (index < 0 || index >= _tabs.length) {
      return;
    }
    setState(() {
      final removed = _tabs.removeAt(index);
      // Dispose after the frame so listeners in the sheet are detached first.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        removed.state.dispose();
      });
      if (_tabs.isEmpty) {
        _tabs.add(_createTab(_homeUrl)..materialized = true);
        _activeIndex = 0;
      } else if (index < _activeIndex) {
        _activeIndex--;
      } else if (_activeIndex >= _tabs.length) {
        _activeIndex = _tabs.length - 1;
      }
      _tabs[_activeIndex].materialized = true;
    });
    _scheduleSave();
  }

  void _closeAllTabs() {
    setState(() {
      final removed = List<_BrowserTab>.of(_tabs);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        for (final tab in removed) {
          tab.state.dispose();
        }
      });
      _tabs
        ..clear()
        ..add(_createTab(_homeUrl)..materialized = true);
      _activeIndex = 0;
    });
    _scheduleSave();
  }

  void _onTabStateChanged(_BrowserTab tab, BrowserState state) {
    if (!_tabs.contains(tab)) {
      return;
    }
    final previousUrl = tab.state.value.currentUrl;
    tab.state.value = state;
    if (previousUrl != state.currentUrl) {
      _scheduleSave();
    }
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 600), _saveTabs);
  }

  Future<void> _saveTabs() async {
    final preferences = _preferences;
    if (preferences == null || _tabs.isEmpty) {
      return;
    }
    final urls = _tabs
        .map((tab) => tab.state.value.currentUrl)
        .where((url) => url.isNotEmpty && url != 'about:blank')
        .toList(growable: false);
    try {
      await preferences.setString(BrowserTabsShell.tabsKey, jsonEncode(urls));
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
        onStateChanged: (state) => _onTabStateChanged(tab, state),
      ),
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
                      return ValueListenableBuilder<BrowserState>(
                        valueListenable: tab.state,
                        builder: (context, state, _) {
                          final isHome = state.currentUrl == homeUrl;
                          final title = isHome
                              ? 'דף הבית'
                              : (state.title.isEmpty || state.title == 'Net Flow'
                                  ? _hostFor(state.currentUrl)
                                  : state.title);
                          final subtitle =
                              isHome ? 'Net Flow' : _hostFor(state.currentUrl);
                          return Material(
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
                              leading: Icon(
                                isHome ? Icons.home_outlined : Icons.public,
                                size: 20,
                              ),
                              title: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                subtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textDirection: TextDirection.ltr,
                                textAlign: TextAlign.right,
                              ),
                              trailing: IconButton(
                                key: Key('browser-tab-close-$index'),
                                tooltip: 'סגור כרטיסייה',
                                icon: const Icon(Icons.close, size: 20),
                                onPressed: () => onClose(index),
                              ),
                              onTap: () => onSelect(index),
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
