import '../chat/chat_models.dart';
import '../kernel/kernel_types.dart';

abstract final class LinkInteractionDecoder {
  static InteractionRequest? decodeRequest(Map<String, Object?>? json) {
    if (json == null) return null;
    final id = json['id'] as String? ?? '';
    final title = json['title'] as String? ?? '';
    if (id.isEmpty) return null;

    switch (json['t']) {
      case 'question':
        final rawQuestions = (json['questions'] as List?) ?? const [];
        final questions = <Question>[];
        for (final entry in rawQuestions) {
          if (entry is! Map) continue;
          final prompt = entry['prompt'] as String? ?? '';
          final header = entry['header'] as String? ?? '';
          final allowMultiple = entry['multiple'] == true;
          final hasOther = entry.containsKey('other');
          final otherRaw = entry['other'];
          final otherLabel = otherRaw is String && otherRaw.isNotEmpty
              ? otherRaw
              : null;
          final rawOptions = (entry['options'] as List?) ?? const [];
          final options = <QuestionOption>[
            for (final opt in rawOptions)
              if (opt is Map)
                QuestionOption(
                  opt['label'] as String? ?? '',
                  description: opt['description'] as String? ?? '',
                ),
          ];
          questions.add(
            Question(
              prompt: prompt,
              header: header,
              options: options,
              allowMultiple: allowMultiple,
              allowOther: hasOther,
              otherLabel: otherLabel,
            ),
          );
        }
        return QuestionRequest(id: id, title: title, questions: questions);

      case 'approval':
        final tool = json['tool'] as String? ?? '';
        final reason = json['reason'] as String?;
        final always = json['always'] as String?;
        ApprovalPreview? preview;
        if (json['preview'] case final Map rawPreview) {
          switch (rawPreview['t']) {
            case 'command':
              preview = CommandPreview(
                rawPreview['command'] as String? ?? '',
                description: rawPreview['description'] as String?,
              );
            case 'diff':
              final rawLines = (rawPreview['lines'] as List?) ?? const [];
              preview = DiffPreview(
                rawPreview['path'] as String? ?? '',
                [
                  for (final line in rawLines)
                    if (line
                        case [
                          final int type,
                          final int? number,
                          final String text,
                        ] when type >= 0 && type < DiffLineType.values.length)
                      DiffLine(DiffLineType.values[type], number ?? 0, text),
                ],
              );
            case 'text':
              preview = TextPreview(rawPreview['text'] as String? ?? '');
          }
        }
        return ApprovalRequest(
          id: id,
          title: title,
          toolName: tool,
          reason: reason,
          alwaysAllowLabel: always,
          preview: preview,
        );
    }
    return null;
  }

  static Map<String, Object?> encodeAnswer(InteractionAnswer answer) =>
      switch (answer) {
        QuestionAnswer(:final skipped) when skipped => {
          't': 'question',
          'skipped': true,
        },
        QuestionAnswer(:final picks) => {
          't': 'question',
          'picks': picks,
        },
        ApprovalAnswer(:final decision, :final message) => {
          't': 'approval',
          'decision': decision.name,
          if (message != null && message.isNotEmpty) 'message': message,
        },
      };
}
