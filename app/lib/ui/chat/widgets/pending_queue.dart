import 'package:flutter/material.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/chat_state.dart';
import '../../common/expand_reveal.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import 'stream_row.dart';

/// 多条等下一轮发送的消息,收成 DSH 队列栏的一行计数;默认折叠,点开才显示
/// 各条气泡(一次发送时单条不经过这里)。
class PendingQueue extends StatefulWidget {
  const PendingQueue({
    super.key,
    required this.prompts,
    required this.buildBubble,
  });

  final List<PendingPrompt> prompts;
  final Widget Function(PendingPrompt prompt) buildBubble;

  @override
  State<PendingQueue> createState() => _PendingQueueState();
}

class _PendingQueueState extends State<PendingQueue> {
  bool _open = false;

  void _toggle() {
    Feel.tick();
    setState(() => _open = !_open);
  }

  @override
  Widget build(BuildContext context) {
    final label = context.l10n.chatQueuedCount(widget.prompts.length);
    final gap = DshThemeStyle.of(context).shapes.inTurnGap;
    final header = StreamRowFrame(
      onTap: _toggle,
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              button: true,
              expanded: _open,
              label: label,
              excludeSemantics: true,
              onTap: _toggle,
              child: Row(
                children: [
                  StreamLead(
                    child: Icon(
                      AppIcons.queued,
                      size: 18,
                      color: DshColors.of(context).textTertiary,
                    ),
                  ),
                  const SizedBox(width: StreamRow.gap),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: StreamRow.label(context),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 4),
          ExcludeSemantics(child: StreamChevron(open: _open)),
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        header,
        ExpandReveal(
          open: _open,
          duration: AppMotion.of(context, AppMotion.standard),
          curve: AppMotion.std,
          child: Padding(
            padding: const EdgeInsets.only(top: AppSpace.xs),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < widget.prompts.length; i++)
                  Padding(
                    padding: EdgeInsets.only(top: i == 0 ? 0 : gap),
                    child: KeyedSubtree(
                      key: ValueKey(widget.prompts[i].requestId),
                      child: widget.buildBubble(widget.prompts[i]),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
