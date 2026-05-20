library omr_template;

// ─── Ana Şablon ──────────────────────────────────────────────────────────────

class OmrTemplate {
  final String templateName;
  final String description;
  final TemplateDimensions dimensions;
  final BubbleSize bubble;

  /// Cevap bölümleri (Türkçe, Matematik, ...)
  final List<AnswerSection> answerSections;

  /// Kimlik/meta bölümleri (TC No, Sınıf, ...)
  final List<MetadataSection> metadataSections;

  OmrTemplate({
    required this.templateName,
    required this.description,
    required this.dimensions,
    required this.bubble,
    required this.answerSections,
    required this.metadataSections,
  });

  factory OmrTemplate.fromJson(Map<String, dynamic> json) {
    return OmrTemplate(
      templateName: json['template_name'] as String,
      description: json['description'] as String,
      dimensions: TemplateDimensions.fromJson(
        json['dimensions'] as Map<String, dynamic>,
      ),
      bubble: BubbleSize.fromJson(json['bubble'] as Map<String, dynamic>),
      answerSections: (json['answer_sections'] as List)
          .map((s) => AnswerSection.fromJson(s as Map<String, dynamic>))
          .toList(),
      metadataSections: (json['metadata_sections'] as List)
          .map((s) => MetadataSection.fromJson(s as Map<String, dynamic>))
          .toList(),
    );
  }
}

// ─── Boyut Modelleri ─────────────────────────────────────────────────────────

class TemplateDimensions {
  final double width;
  final double height;

  TemplateDimensions({required this.width, required this.height});

  factory TemplateDimensions.fromJson(Map<String, dynamic> json) =>
      TemplateDimensions(
        width: (json['width'] as num).toDouble(),
        height: (json['height'] as num).toDouble(),
      );
}

class BubbleSize {
  final double width;
  final double height;

  BubbleSize({required this.width, required this.height});

  factory BubbleSize.fromJson(Map<String, dynamic> json) => BubbleSize(
    width: (json['width'] as num).toDouble(),
    height: (json['height'] as num).toDouble(),
  );
}

class SectionOrigin {
  final double x;
  final double y;

  SectionOrigin({required this.x, required this.y});

  factory SectionOrigin.fromJson(Map<String, dynamic> json) => SectionOrigin(
    x: (json['x'] as num).toDouble(),
    y: (json['y'] as num).toDouble(),
  );
}

class SectionLayout {
  final int rows;
  final int cols;

  SectionLayout({required this.rows, required this.cols});

  factory SectionLayout.fromJson(Map<String, dynamic> json) =>
      SectionLayout(rows: json['rows'] as int, cols: json['cols'] as int);
}

class SectionSpacing {
  final double horizontal;
  final double vertical;

  SectionSpacing({required this.horizontal, required this.vertical});

  factory SectionSpacing.fromJson(Map<String, dynamic> json) => SectionSpacing(
    horizontal: (json['horizontal'] as num).toDouble(),
    vertical: (json['vertical'] as num).toDouble(),
  );
}

// ─── Cevap Bölümü ────────────────────────────────────────────────────────────

class AnswerSection {
  final String id;
  final String label;
  final SectionOrigin origin;
  final SectionLayout layout;
  final SectionSpacing spacing;
  final List<String> choices;

  AnswerSection({
    required this.id,
    required this.label,
    required this.origin,
    required this.layout,
    required this.spacing,
    required this.choices,
  });

  factory AnswerSection.fromJson(Map<String, dynamic> json) => AnswerSection(
    id: json['id'] as String,
    label: json['label'] as String,
    origin: SectionOrigin.fromJson(json['origin'] as Map<String, dynamic>),
    layout: SectionLayout.fromJson(json['layout'] as Map<String, dynamic>),
    spacing: SectionSpacing.fromJson(json['spacing'] as Map<String, dynamic>),
    choices: List<String>.from(json['choices'] as List),
  );
}

// ─── Meta Bölümü (TC No, Sınıf, Kitapçık Türü...) ───────────────────────────

class MetadataSection {
  final String id;
  final String label;
  final String type; // digit_grid | single_column | single_row
  final SectionOrigin origin;
  final SectionLayout layout;
  final SectionSpacing spacing;
  final List<String> choices;

  MetadataSection({
    required this.id,
    required this.label,
    required this.type,
    required this.origin,
    required this.layout,
    required this.spacing,
    required this.choices,
  });

  factory MetadataSection.fromJson(Map<String, dynamic> json) =>
      MetadataSection(
        id: json['id'] as String,
        label: json['label'] as String,
        type: json['type'] as String,
        origin: SectionOrigin.fromJson(json['origin'] as Map<String, dynamic>),
        layout: SectionLayout.fromJson(json['layout'] as Map<String, dynamic>),
        spacing: SectionSpacing.fromJson(
          json['spacing'] as Map<String, dynamic>,
        ),
        choices: List<String>.from(json['choices'] as List),
      );
}

// ─── Sonuç Modelleri ─────────────────────────────────────────────────────────

/// Tek bir soru için sonuç
class QuestionResult {
  final String sectionId;
  final String sectionLabel;
  final int questionNumber; // 1'den başlar, her ders için ayrı
  final String? markedChoice; // null = boş bırakılmış
  final bool multiMark; // Birden fazla şık işaretlendi mi?
  final Map<String, double> fillRatios; // Her şık için doluluk oranı (0.0-1.0)

  QuestionResult({
    required this.sectionId,
    required this.sectionLabel,
    required this.questionNumber,
    required this.markedChoice,
    required this.multiMark,
    required this.fillRatios,
  });

  Map<String, dynamic> toJson() => {
    'section': sectionId,
    'question': questionNumber,
    'answer': markedChoice,
    'multi_mark': multiMark,
    'fill_ratios': fillRatios,
  };
}

/// Meta alan sonucu (TC No, Sınıf, vs.)
class MetadataResult {
  final String sectionId;
  final String label;
  final String value; // Okunan değer (örn. "12345678901")

  MetadataResult({
    required this.sectionId,
    required this.label,
    required this.value,
  });
}

/// Tüm tarama oturumu için özet sonuç
class OmrScanResult {
  final String templateName;
  final List<QuestionResult> questions;
  final List<MetadataResult> metadata;
  final DateTime scannedAt;
  final bool isLowResolution;

  OmrScanResult({
    required this.templateName,
    required this.questions,
    required this.metadata,
    required this.scannedAt,
    required this.isLowResolution,
  });

  List<QuestionResult> questionsForSection(String sectionId) =>
      questions.where((q) => q.sectionId == sectionId).toList();

  int get answeredCount =>
      questions.where((q) => q.markedChoice != null).length;
  int get blankCount => questions.where((q) => q.markedChoice == null).length;
  int get multiMarkCount => questions.where((q) => q.multiMark).length;
  int get totalCount => questions.length;

  String? getMetadata(String sectionId) {
    try {
      return metadata.firstWhere((m) => m.sectionId == sectionId).value;
    } catch (_) {
      return null;
    }
  }
}
