import 'dart:async';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import '../services/ai_router_chat_adapter.dart';
import '../services/module_update_guard.dart';

class AiRouterConnectButton extends StatefulWidget {
  final RouterAiChatAdapter adapter;
  final Future<void> Function(String model) onConnected;
  final bool enabled;
  final ValueChanged<bool>? onBusyChanged;
  final Future<bool> Function(Uri)? openRouter;

  const AiRouterConnectButton({
    super.key,
    required this.adapter,
    required this.onConnected,
    this.enabled = true,
    this.onBusyChanged,
    this.openRouter,
  });

  @override
  State<AiRouterConnectButton> createState() => _AiRouterConnectButtonState();
}

class _AiRouterConnectButtonState extends State<AiRouterConnectButton> {
  bool _isBusy = false;
  int _generation = 0;
  ModuleUpdateLease? _lease;

  bool _isValid(int gen, RouterAiChatAdapter adapter) {
    return mounted && gen == _generation && identical(adapter, widget.adapter);
  }

  void _cancelCurrentTask({bool notify = true}) {
    ++_generation;
    _lease?.release();
    _lease = null;
    _isBusy = false;
    if (notify) {
      setState(() {});
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onBusyChanged?.call(false);
      });
    }
  }

  @override
  void didUpdateWidget(AiRouterConnectButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.adapter, oldWidget.adapter)) {
      final bool wasBusy = _isBusy;
      _cancelCurrentTask(notify: false);
      final int cancelGeneration = _generation;
      final ValueChanged<bool>? notify = widget.onBusyChanged;
      if (wasBusy) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _generation == cancelGeneration) {
            notify?.call(false);
          }
        });
      }
    }
  }

  @override
  void dispose() {
    _cancelCurrentTask(notify: false);
    super.dispose();
  }

  Future<void> _handleConnect() async {
    if (!widget.enabled || _isBusy) return;

    final int gen = ++_generation;
    final capturedAdapter = widget.adapter;
    final lease = ModuleUpdateGuard.instance.acquire('ai-router-account-link');
    _lease = lease;

    setState(() => _isBusy = true);
    widget.onBusyChanged?.call(true);

    try {
      await capturedAdapter.refresh();
      if (!_isValid(gen, capturedAdapter)) return;

      final accounts = capturedAdapter.accounts;
      if (accounts.isEmpty) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('연결 가능한 계정이 없습니다.')));
        return;
      }

      if (!mounted) return;
      final selectedId = await showModalBottomSheet<String>(
        context: context,
        builder: (context) => ListView(
          shrinkWrap: true,
          children: accounts.map((acc) => ListTile(
            key: ValueKey('ai-router-account-${acc['id']}'),
            title: Text('${acc['name']} (${acc['model'] ?? 'unknown'} - ${acc['provider'] ?? 'unknown'})'),
            onTap: () => Navigator.pop(context, acc['id']),
          )).toList(),
        ),
      );

      if (selectedId == null || !_isValid(gen, capturedAdapter)) return;

      final pairing = await capturedAdapter.beginConnect(selectedId);
      if (!_isValid(gen, capturedAdapter)) return;

      if (pairing['pairingId'] is! String || pairing['pairingSecret'] is! String) {
        throw Exception('Invalid pairing response');
      }
      final pairingId = pairing['pairingId'] as String;
      final pairingSecret = pairing['pairingSecret'] as String;

      final bool success = await capturedAdapter.finishConnect(selectedId, pairingId, pairingSecret);
      if (!_isValid(gen, capturedAdapter)) return;
      if (success) {
        await capturedAdapter.refresh();
        if (!_isValid(gen, capturedAdapter)) return;
        await widget.onConnected('router:$selectedId');
        return;
      }

      if (!_isValid(gen, capturedAdapter)) return;
      final endpoint = capturedAdapter.endpoint;
      if (endpoint != null) {
        bool opened = false;
        if (widget.openRouter != null) {
          opened = await widget.openRouter!(endpoint);
        } else {
          opened = await launchUrl(endpoint, mode: LaunchMode.externalApplication);
        }
        if (!_isValid(gen, capturedAdapter)) return;

        if (!opened) {
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('연결 창을 열 수 없습니다.')));
          return;
        }

        final stopwatch = Stopwatch()..start();
        while (stopwatch.elapsed.inMinutes < 5) {
          await Future.delayed(const Duration(seconds: 2));
          if (!_isValid(gen, capturedAdapter)) break;

          final bool polled = await capturedAdapter.finishConnect(selectedId, pairingId, pairingSecret);
          if (!_isValid(gen, capturedAdapter)) return;
          if (polled) {
            await capturedAdapter.refresh();
            if (!_isValid(gen, capturedAdapter)) return;
            await widget.onConnected('router:$selectedId');
            return;
          }
        }
        stopwatch.stop();
      }
    } catch (e) {
      if (mounted && gen == _generation) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('연결 과정 중 오류가 발생했습니다.')));
      }
    } finally {
      lease.release();
      if (identical(_lease, lease)) {
        _lease = null;
      }
      if (mounted && gen == _generation) {
        setState(() => _isBusy = false);
        widget.onBusyChanged?.call(false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return _isBusy
        ? Row(mainAxisSize: MainAxisSize.min, children: [
            const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: 8),
            TextButton(
              onPressed: () {
                setState(() => _cancelCurrentTask(notify: false));
                widget.onBusyChanged?.call(false);
              },
              child: const Text('연결 취소'),
            ),
          ])
        : ElevatedButton(
            key: const ValueKey('ai-router-connect'),
            onPressed: widget.enabled ? _handleConnect : null,
            child: const Text('AI Router 연결'),
          );
  }
}
