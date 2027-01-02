import 'package:flutter/material.dart';

/// Session-only. No sensor access or persistence. Zero restores the host.
class AdaptiveHomeChoice extends StatefulWidget {
  const AdaptiveHomeChoice({super.key, required this.onChanged});
  final ValueChanged<int> onChanged;

  @override
  State<AdaptiveHomeChoice> createState() => _AdaptiveHomeChoiceState();
}

class _AdaptiveHomeChoiceState extends State<AdaptiveHomeChoice> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  int _mode = 0;
  static const _modes = ['기본 화면', '최소 유지', '복귀', '평소'];
  static const _moods = ['무기력·방전', '불안·조급', '평온·맑음'];
  final _preferred = <int, int>{};
  int? _mood;
  void _choose(int mode) {
    setState(() {
      _mode = mode;
      if (mode == 0) {
        _preferred.clear();
        _mood = null;
      } else if (_mood != null) {
        _preferred[_mood!] = mode;
      }
    });
    widget.onChanged(mode);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return ExpansionTile(
    maintainState: true,
    tilePadding: EdgeInsets.zero,
    title: Text('맞춤 홈 · ${_modes[_mode]}'),
    children: [
      const Text('지금 기분을 고르면 홈 구성이 바뀌어요. 직접 고른 구성은 이 화면에서만 기억해요. 기본 화면으로 돌아가면 초기화돼요.'),
      Wrap(spacing: 6, children: [
        for (var i = 0; i < _moods.length; i++)
          ChoiceChip(label: Text(_moods[i]), selected: _mood == i,
            onSelected: (_) {
              _mood = i;
              _choose(_preferred[i] ?? (i + 1));
            }),
      ]),
      Wrap(spacing: 6, children: [
        for (var i = 0; i < _modes.length; i++)
          ChoiceChip(label: Text(_modes[i]), selected: _mode == i,
            onSelected: (_) => _choose(i)),
      ]),
    ],
  );
  }
}
