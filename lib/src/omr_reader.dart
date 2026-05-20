import 'dart:typed_data';
import 'dart:math' as math;
import 'package:opencv_dart/opencv_dart.dart' as cv;
import 'omr_template.dart';

// ─────────────────────────────────────────────────────────────────────────────
// PROFESYONEl OMR YAKLAŞIMI
// Literatürde kullanılan yöntem (OMRChecker, OpenCV OMR vb.):
//  1. Perspektif warp ile formu sabit boyuta getir (zaten yapılıyor ✓)
//  2. Adaptif threshold ile her kabarcığı ikili görüntüde bul
//  3. Kontur analizi ile tüm kabarcıkları (dolu+boş) tespit et
//  4. Y ekseninde kümeleme → 20 satır pozisyonu
//  5. Her bölüm için X ekseninde kümeleme → 5 sütun pozisyonu
//  6. Her ROI için karanlık piksel oranı ölç → cevabı belirle
// ─────────────────────────────────────────────────────────────────────────────

class _DetectedGrid {
  final List<double> rowYs; // 20 satır merkezi (piksel)
  final List<List<double>> secColXs; // her bölüm için 5 sütun merkezi (piksel)
  final bool success;
  final String debugMsg;
  final double affineScaleX;
  final double affineOffsetX;
  final double affineScaleY;
  final double affineOffsetY;
  final List<(double, double)> rawBubbles;

  _DetectedGrid({
    required this.rowYs,
    required this.secColXs,
    required this.success,
    required this.debugMsg,
    this.affineScaleX = 1.0,
    this.affineOffsetX = 0.0,
    this.affineScaleY = 1.0,
    this.affineOffsetY = 0.0,
    this.rawBubbles = const [],
  });

  double mapX(double scaledJsonX) => scaledJsonX * affineScaleX + affineOffsetX;
  double mapY(double scaledJsonY) => scaledJsonY * affineScaleY + affineOffsetY;
}

// ─── Kontur tabanlı kabarcık tespiti ─────────────────────────────────────────

_DetectedGrid _detectGrid(cv.Mat gray, OmrTemplate tmpl, {bool isPoorQuality = false}) {
  final scaleX = gray.cols / tmpl.dimensions.width;
  final scaleY = gray.rows / tmpl.dimensions.height;

  // 1. Cevap bölgesini kırp (üst header'ı ve etiketleri DIŞARIDA bırak)
  // NOT: Eski değer 2.5x spacing idi → "A B C D" harf etiketleri ROI içine giriyordu.
  //      Şimdi sadece 0.5x spacing yukarı bakıyoruz → sadece baloncuklar dahil.
  final firstSec = tmpl.answerSections.first;
  final lastSec = tmpl.answerSections.last;

  final roiY1 = ((firstSec.origin.y - firstSec.spacing.vertical * 0.5) * scaleY)
      .toInt()
      .clamp(0, gray.rows - 1);
  final roiY2 =
      ((firstSec.origin.y +
                  firstSec.layout.rows * firstSec.spacing.vertical +
                  firstSec.spacing.vertical * 1.0) *
              scaleY)
          .toInt()
          .clamp(0, gray.rows);
  final roiX1 =
      ((firstSec.origin.x - firstSec.spacing.horizontal * 0.5) * scaleX)
          .toInt()
          .clamp(0, gray.cols - 1);
  final roiX2 =
      ((lastSec.origin.x +
                  (lastSec.layout.cols) * lastSec.spacing.horizontal +
                  lastSec.spacing.horizontal * 0.5) *
              scaleX)
          .toInt()
          .clamp(0, gray.cols);

  if (roiY2 <= roiY1 || roiX2 <= roiX1) {
    return _fallback(tmpl, scaleX, scaleY, 'ROI invalid');
  }

  final roi = gray.region(cv.Rect(roiX1, roiY1, roiX2 - roiX1, roiY2 - roiY1));

  // Dinamik block size hesapla (balon genişliğinin ~1.5 katı)
  int detectBlockSize = (tmpl.bubble.width * scaleX * 1.5).toInt();
  if (detectBlockSize % 2 == 0) detectBlockSize += 1;
  if (detectBlockSize < 11) detectBlockSize = 11;

  // 2. Adaptif threshold — her kabarcığı siyah/beyaz yap
  final thresh = cv.adaptiveThreshold(
    roi,
    255,
    cv.ADAPTIVE_THRESH_GAUSSIAN_C,
    cv.THRESH_BINARY_INV,
    detectBlockSize,
    4,
  );

  // 3. Morfolojik işlem
  cv.Mat cleaned;
  final kernel = cv.getStructuringElement(cv.MORPH_ELLIPSE, (3, 3));
  if (isPoorQuality) {
    // Moiré kopuk çizgilerini birleştir, sonra küçük gürültüyü temizle
    final closed = cv.morphologyEx(thresh, cv.MORPH_CLOSE, kernel);
    cleaned = cv.morphologyEx(closed, cv.MORPH_OPEN, kernel);
    closed.dispose();
  } else {
    cleaned = cv.morphologyEx(thresh, cv.MORPH_OPEN, kernel);
  }

  // 4. Konturları bul
  final contoursResult = cv.findContours(
    cleaned,
    cv.RETR_EXTERNAL,
    cv.CHAIN_APPROX_SIMPLE,
  );
  final contours = contoursResult.$1;

  // 5. Kabarcık boyut filtresi
  final rExpected = (tmpl.bubble.width * math.min(scaleX, scaleY)) / 2.0;
  final double minFactor = isPoorQuality ? 0.35 : 0.4;
  final double maxFactor = isPoorQuality ? 2.0 : 1.8;
  final areaMin = math.pi * math.pow(rExpected * minFactor, 2);
  final areaMax = math.pi * math.pow(rExpected * maxFactor, 2);

  final List<(double cx, double cy)> bubbles = [];

  for (int i = 0; i < contours.length; i++) {
    final area = cv.contourArea(contours[i]);
    if (area < areaMin || area > areaMax) continue;

    // 5a. Yuvarlaklık (circularity = 4π*A/P²)
    final peri = cv.arcLength(contours[i], true);
    if (peri <= 0) continue;
    final circularity = (4 * math.pi * area) / (peri * peri);
    final minCircularity = isPoorQuality ? 0.25 : 0.35;
    if (circularity < minCircularity) continue;

    // 5b. En-boy oranı (aspect ratio) — yuvarlaklar ~1.0 civarı olmalı
    // Harfler (A, B, C, D) ve zamanlama çizgileri çok uzun veya çok geniş olur
    final rect = cv.boundingRect(contours[i]);
    if (rect.width <= 0 || rect.height <= 0) continue;
    final aspectRatio = rect.width / rect.height;
    if (aspectRatio < 0.5 || aspectRatio > 2.0) continue;

    // 5c. Doluluk oranı (extent = area / boundingRectArea)
    // Gerçek baloncuklar (daire) → extent ≈ π/4 ≈ 0.78
    // Harfler, çizgiler ve gürültü → extent çok düşük
    final rectArea = rect.width * rect.height;
    if (rectArea <= 0) continue;
    final extent = area / rectArea;
    if (extent < 0.45) continue;

    // Global koordinata çevir
    final cx = rect.x + rect.width / 2.0 + roiX1;
    final cy = rect.y + rect.height / 2.0 + roiY1;
    bubbles.add((cx, cy));
  }

  try {
    roi.dispose();
    thresh.dispose();
    kernel.dispose();
    cleaned.dispose();
  } catch (_) {}

  if (bubbles.length < 25) {
    return _fallback(
      tmpl,
      scaleX,
      scaleY,
      'Too few bubbles: ${bubbles.length}',
    );
  }

  // 6. Y ekseninde kümeleme → satır merkezleri
  final rowClusters = _clusterAxis(
    bubbles.map((b) => b.$2).toList(),
    gap: firstSec.spacing.vertical * scaleY * 0.45,
  );
  final rowYs = rowClusters.map((c) => c.$1).toList();

  // 20 satırı seç.
  // Beklenen ilk satır (Q1) Y koordinatını şablondan alıyoruz.
  // Tespit edilen satırlar arasından bu beklenen değere en yakın olanı Q1 kabul edip
  // oradan itibaren 20 satır alıyoruz. Böylece alttaki/üstteki sahte kabarcıklar atılır.
  final targetRows = firstSec.layout.rows;
  if (rowYs.length < targetRows ~/ 2) {
    return _fallback(tmpl, scaleX, scaleY, 'Too few rows: ${rowYs.length}');
  }

  // Tespit edilen satırları beklenen konumlara tuttur (snap)
  final selectedRows = _fitToExpected(
    rowYs,
    targetRows,
    firstSec.origin.y * scaleY,
    firstSec.spacing.vertical * scaleY,
  );

  // 7. Her bölüm için X kümeleme
  final List<List<double>> secColXs = [];
  for (int si = 0; si < tmpl.answerSections.length; si++) {
    final sec = tmpl.answerSections[si];
    // Arama penceresini genişlet ki kağıt sağa/sola kaydığında E şıkkı dışarıda kalmasın
    final xMin = (sec.origin.x - sec.spacing.horizontal * 2.5) * scaleX;
    final xMax =
        (sec.origin.x + (sec.layout.cols + 1.5) * sec.spacing.horizontal) *
        scaleX;

    final secBubbles = bubbles
        .where((b) => b.$1 >= xMin && b.$1 <= xMax)
        .map((b) => b.$1)
        .toList();

    if (secBubbles.length < sec.layout.cols) {
      // Fallback: JSON koordinatlarını kullan
      secColXs.add(
        List.generate(
          sec.layout.cols,
          (c) => (sec.origin.x + c * sec.spacing.horizontal) * scaleX,
        ),
      );
      continue;
    }

    final colClusters = _clusterAxis(
      secBubbles,
      gap: sec.spacing.horizontal * scaleX * 0.45,
    );

    final colXs = colClusters.map((c) => c.$1).toList();
    secColXs.add(
      _fitToExpected(
        colXs,
        sec.layout.cols,
        sec.origin.x * scaleX,
        sec.spacing.horizontal * scaleX,
      ),
    );
  }

  // 8. Affine Katsayılarını Hesapla (Görüntü ekrandan çekildiğinde oluşan büzülmeleri düzeltmek için)
  double affScaleX = 1.0;
  double affOffsetX = 0.0;
  double affScaleY = 1.0;
  double affOffsetY = 0.0;

  if (selectedRows.length > 1) {
    double physY1 = selectedRows.first;
    double physY2 = selectedRows.last;
    double jsonY1 = firstSec.origin.y * scaleY;
    double jsonY2 = (firstSec.origin.y + (firstSec.layout.rows - 1) * firstSec.spacing.vertical) * scaleY;
    
    if (jsonY2 - jsonY1 > 0) {
      double ratio = (physY2 - physY1) / (jsonY2 - jsonY1);
      if (ratio > 0.5 && ratio < 2.0) {
        affScaleY = ratio;
        affOffsetY = physY1 - (jsonY1 * affScaleY);
      }
    }
  }

  if (secColXs.isNotEmpty && secColXs.first.isNotEmpty && secColXs.last.isNotEmpty) {
    double physX1 = secColXs.first.first;
    double physX2 = secColXs.last.last;
    double jsonX1 = firstSec.origin.x * scaleX;
    final lastSec = tmpl.answerSections.last;
    double jsonX2 = (lastSec.origin.x + (lastSec.layout.cols - 1) * lastSec.spacing.horizontal) * scaleX;
    
    if (jsonX2 - jsonX1 > 0) {
      double ratio = (physX2 - physX1) / (jsonX2 - jsonX1);
      if (ratio > 0.5 && ratio < 2.0) {
        affScaleX = ratio;
        affOffsetX = physX1 - (jsonX1 * affScaleX);
      }
    }
  }

  return _DetectedGrid(
    rowYs: selectedRows,
    secColXs: secColXs,
    success: true,
    debugMsg: 'OK bubbles:${bubbles.length} rows:${selectedRows.length}',
    affineScaleX: affScaleX,
    affineOffsetX: affOffsetX,
    affineScaleY: affScaleY,
    affineOffsetY: affOffsetY,
    rawBubbles: bubbles,
  );
}

// ─── Yardımcılar ─────────────────────────────────────────────────────────────

List<(double, int)> _clusterAxis(List<double> vals, {required double gap}) {
  if (vals.isEmpty) return [];
  vals = List.of(vals)..sort();
  final groups = <List<double>>[];
  var current = [vals[0]];
  for (int i = 1; i < vals.length; i++) {
    if (vals[i] - current.last <= gap) {
      current.add(vals[i]);
    } else {
      groups.add(current);
      current = [vals[i]];
    }
  }
  groups.add(current);
  // Ortalama (merkez) ve eleman sayısını döndür
  return groups
      .map((g) => (g.reduce((a, b) => a + b) / g.length, g.length))
      .toList();
}

/// Tespit edilen merkezleri beklenen konumlara hizala (snap).
List<double> _fitToExpected(
  List<double> detected,
  int count,
  double originX,
  double spacingX,
) {
  if (detected.isEmpty) {
    return List.generate(count, (i) => originX + i * spacingX);
  }

  final sorted = List.of(detected)..sort();

  // 1. Olası tüm 'count' uzunluklu ardışık alt dizilimleri (subsequences) dene.
  // Görüntü kaymış, büzülmüş veya fazladan gürültü/çizgi (timing marks) algılanmış olabilir.
  // Eğer kendi içinde eşit aralıklı olan 'count' adetlik bir grup bulursak, bu tam aradığımız şeydir.
  if (sorted.length >= count) {
    double bestScore = double.infinity;
    List<double>? bestSubset;

    for (int i = 0; i <= sorted.length - count; i++) {
      final subset = sorted.sublist(i, i + count);
      
      double avgSpacing = (subset.last - subset.first) / (count - 1);
      if (avgSpacing <= 0) continue;
      
      // Aralıklar ne kadar tutarlı? Maksimum sapmayı bul.
      double maxDeviation = 0.0;
      for (int j = 0; j < count - 1; j++) {
        double diff = subset[j + 1] - subset[j];
        double dev = (diff - avgSpacing).abs();
        if (dev > maxDeviation) maxDeviation = dev;
      }

      // Bulunan aralık, şablondaki aralığa "kabaca" benzemeli (aşırı dar veya geniş olmamalı)
      double ratio = avgSpacing / spacingX;
      if (ratio > 0.4 && ratio < 2.5) {
        // Puan = Maksimum sapma (ne kadar eşit aralıklıysa o kadar iyi)
        if (maxDeviation < bestScore) {
          bestScore = maxDeviation;
          bestSubset = subset;
        }
      }
    }

    // Eğer eşit aralıklı güzel bir alt dizilim bulduysak DOĞRUDAN ONU KULLAN!
    if (bestSubset != null) {
      double avgSpacing = (bestSubset.last - bestSubset.first) / (count - 1);
      // Sapma payı, ortalama aralığın %60'ından küçükse bu çok iyi bir gruptur.
      if (bestScore < avgSpacing * 0.60) {
         return bestSubset;
      }
    }
  }

  // 2. Eğer eşit aralıklı tam bir set bulamadıysak (bazı sütunlar silik çıkmış olabilir)
  // Beklenen (JSON) aralıkları kullanarak boşlukları dolduracağız, ancak 
  // başlangıç noktasını (originX) tespit edilen ilk mantıklı noktaya "snap"leyeceğiz.
  final result = <double>[];
  double currentExpected = originX;
  
  // Görüntü kaymasını telafi etmek için ilk noktayı bul
  double bestStartDist = double.infinity;
  int startIndex = -1;
  for (int j = 0; j < sorted.length; j++) {
    double dist = (sorted[j] - originX).abs();
    if (dist < bestStartDist && dist < spacingX * 2.0) {
      bestStartDist = dist;
      startIndex = j;
    }
  }
  
  if (startIndex != -1) {
    currentExpected = sorted[startIndex]; 
  }

  int lastUsedIndex = -1;
  for (int i = 0; i < count; i++) {
    int bestIndex = -1;
    double bestDist = double.infinity;

    for (int j = lastUsedIndex + 1; j < sorted.length; j++) {
      final d = sorted[j];
      final dist = (d - currentExpected).abs();
      if (dist < bestDist) {
        bestDist = dist;
        bestIndex = j;
      }
    }

    if (bestIndex != -1 && bestDist < spacingX * 0.85) {
      result.add(sorted[bestIndex]);
      currentExpected = sorted[bestIndex] + spacingX;
      lastUsedIndex = bestIndex;
    } else {
      // Bulunamadı, tahmini konumu ekle
      result.add(currentExpected);
      currentExpected += spacingX;
    }
  }
  return result;
}

_DetectedGrid _fallback(
  OmrTemplate tmpl,
  double scaleX,
  double scaleY,
  String msg,
) {
  final first = tmpl.answerSections.isNotEmpty
      ? tmpl.answerSections.first
      : null;
  final oY = (first?.origin.y ?? 702.0) * scaleY;
  final spY = (first?.spacing.vertical ?? 33.0) * scaleY;
  final rows = List.generate(first?.layout.rows ?? 20, (i) => oY + i * spY);

  final secCols = tmpl.answerSections
      .map(
        (sec) => List.generate(
          sec.layout.cols,
          (c) => (sec.origin.x + c * sec.spacing.horizontal) * scaleX,
        ),
      )
      .toList();

  return _DetectedGrid(
    rowYs: rows,
    secColXs: secCols,
    success: false,
    debugMsg: msg,
    rawBubbles: [],
  );
}

// ─── Ana Analiz ──────────────────────────────────────────────────────────────

OmrScanResult analyzeOmrSheet(Uint8List warpedJpgBytes, OmrTemplate template) {
  final colorMat = cv.imdecode(warpedJpgBytes, cv.IMREAD_COLOR);
  final grayMat = cv.cvtColor(colorMat, cv.COLOR_BGR2GRAY);
  final blurred = cv.gaussianBlur(grayMat, (5, 5), 0);

  // --- Fotoğraf Çekildikten Sonra Kalite ve Çözünürlük Analizi ---
  final laplacian = cv.laplacian(grayMat, cv.MatType.CV_64F);
  final meanStd = cv.meanStdDev(laplacian);
  final blurVariance = meanStd.$2.val1 * meanStd.$2.val1;
  laplacian.dispose();
  meanStd.$1.dispose();
  meanStd.$2.dispose();

  // Kamera megapikseli yüksek olsa bile, ekrandan çekilen fotoğraflarda Moiré 
  // yüzünden piksellenme ve efektif netlik kaybı (düşük varyans) oluşur.
  final isPoorQuality = blurVariance < 150.0 || (grayMat.cols * grayMat.rows) < 1000000;

  // Kabarcık tespiti (gri, bulanıklaştırılmış)
  final grid = _detectGrid(blurred, template, isPoorQuality: isPoorQuality);

  final scaleX = grayMat.cols / template.dimensions.width;
  final scaleY = grayMat.rows / template.dimensions.height;
  final bwPx = template.bubble.width * scaleX;
  final bhPx = template.bubble.height * scaleY;

  // Okuma için dinamik block size hesapla (balon genişliğinin ~1.5 katı, en az 31, tek sayı)
  int blockSize = (bwPx * 1.5).toInt();
  if (blockSize % 2 == 0) blockSize += 1;
  if (blockSize < 31) blockSize = 31;

  // Görüntüdeki küçük gürültüleri gidermek için hafif bulanıklaştırma
  final readMat = cv.gaussianBlur(grayMat, (3, 3), 0);

  // Okuma için adaptif threshold (THRESH_BINARY: siyah=dolu, beyaz=boş)
  final thresh = cv.adaptiveThreshold(
    readMat,
    255,
    cv.ADAPTIVE_THRESH_GAUSSIAN_C,
    cv.THRESH_BINARY,
    blockSize,
    5, // C=5: Kağıt dokusu ve gölgeleri daha iyi temizler
  );
  readMat.dispose();

  final List<QuestionResult> questionResults = [];

  for (int si = 0; si < template.answerSections.length; si++) {
    final section = template.answerSections[si];
    final colXsPx = si < grid.secColXs.length
        ? grid.secColXs[si]
        : List.generate(
            section.layout.cols,
            (c) => (section.origin.x + c * section.spacing.horizontal) * scaleX,
          );

    for (int row = 0; row < section.layout.rows; row++) {
      final byPx = row < grid.rowYs.length
          ? grid.rowYs[row]
          : (section.origin.y + row * section.spacing.vertical) * scaleY;

      final Map<String, double> fillRatios = {};
      for (int col = 0; col < section.choices.length; col++) {
        final bxPx = col < colXsPx.length
            ? colXsPx[col]
            : (section.origin.x + col * section.spacing.horizontal) * scaleX;

        fillRatios[section.choices[col]] = _measureFillSnapped(
          thresh,
          bxPx,
          byPx,
          bwPx,
          bhPx,
        );
      }

      final sorted = fillRatios.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));

      // Bağıl Eşikleme (Relative Thresholding)
      double sumOthers = 0.0;
      for (int i = 1; i < sorted.length; i++) {
        sumOthers += sorted[i].value;
      }
      final avgOthers = sorted.length > 1 ? sumOthers / (sorted.length - 1) : 0.0;

      // threshold: Daha dar merkez ölçümü nedeniyle mutlak sınır düşürüldü
      const absThreshold = 0.15;
      
      final isMarked = sorted.isNotEmpty && 
                       sorted.first.value > absThreshold && 
                       (avgOthers == 0.0 || sorted.first.value > avgOthers * 1.30);

      final topChoice = isMarked ? sorted.first.key : null;
      
      final multiMark =
          sorted.length >= 2 &&
          sorted[1].value > absThreshold &&
          (avgOthers == 0.0 || sorted[1].value > avgOthers * 1.30) &&
          sorted[1].value > sorted[0].value * 0.70;

      questionResults.add(
        QuestionResult(
          sectionId: section.id,
          sectionLabel: section.label,
          questionNumber: row + 1,
          markedChoice: topChoice,
          multiMark: multiMark,
          fillRatios: fillRatios,
        ),
      );
    }
  }

  // Meta okuma
  final List<MetadataResult> metadataResults = [];
  for (final sec in template.metadataSections) {
    metadataResults.add(
      MetadataResult(
        sectionId: sec.id,
        label: sec.label,
        value: _readMeta(sec, grayMat, template, scaleX, scaleY, grid),
      ),
    );
  }

  // Moiré dalgalanması yüksek frekanslı bir gürültü olduğu için blurVariance'ı 
  // DÜŞÜRMEZ, aksine YÜKSELTİR. Bu yüzden Moiré'li fotoğraflar blur testinden geçer.
  // Ancak Moiré yüzünden baloncuklar silineceği için grid.success = false döner.
  // Bu yüzden grid tespit edilemediyse de düşük kalite / hatalı çekim uyarısı veriyoruz.
  final isLowResolution = isPoorQuality || !grid.success;

  try {
    colorMat.dispose();
    grayMat.dispose();
    blurred.dispose();
    thresh.dispose();
  } catch (_) {}

  return OmrScanResult(
    templateName: template.templateName,
    questions: questionResults,
    metadata: metadataResults,
    scannedAt: DateTime.now(),
    isLowResolution: isLowResolution,
  );
}

// ─── Debug ───────────────────────────────────────────────────────────────────

Uint8List drawDebugRois(Uint8List warpedJpgBytes, OmrTemplate template) {
  final grayMat = cv.imdecode(warpedJpgBytes, cv.IMREAD_GRAYSCALE);
  final blurred = cv.gaussianBlur(grayMat, (5, 5), 0);
  final grid = _detectGrid(blurred, template);
  try {
    grayMat.dispose();
    blurred.dispose();
  } catch (_) {}

  final mat = cv.imdecode(warpedJpgBytes, cv.IMREAD_COLOR);
  final scaleX = mat.cols / template.dimensions.width;
  final scaleY = mat.rows / template.dimensions.height;
  final bwPx = (template.bubble.width * scaleX).toInt();
  final bhPx = (template.bubble.height * scaleY).toInt();

  // --- RAW BUBBLE MERKEZLERİNİ ÇİZ (Sarı nokta) ---
  for (final b in grid.rawBubbles) {
    cv.circle(
      mat,
      cv.Point(b.$1.toInt(), b.$2.toInt()),
      2,
      cv.Scalar(0, 255, 255, 255), // Yellow
      thickness: cv.FILLED,
    );
  }

  // Durum metni
  final color = grid.success ? cv.Scalar(0, 220, 0) : cv.Scalar(0, 0, 255);
  cv.putText(
    mat,
    grid.success ? 'GRID OK: ${grid.debugMsg}' : 'GRID FAIL: ${grid.debugMsg}',
    cv.Point(20, 110),
    cv.FONT_HERSHEY_SIMPLEX,
    0.6,
    color,
    thickness: 2,
  );

  // Tespit edilen satır Y konumları — mavi yatay çizgiler
  for (final y in grid.rowYs) {
    cv.line(
      mat,
      cv.Point(80, y.toInt()),
      cv.Point(mat.cols - 80, y.toInt()),
      cv.Scalar(220, 80, 0),
      thickness: 1,
    );
  }

  int drawn = 0, skipped = 0;

  // Cevap ROI'leri — YEŞİL
  for (int si = 0; si < template.answerSections.length; si++) {
    final section = template.answerSections[si];
    final colXsPx = si < grid.secColXs.length
        ? grid.secColXs[si]
        : List.generate(
            section.layout.cols,
            (c) => (section.origin.x + c * section.spacing.horizontal) * scaleX,
          );

    for (int row = 0; row < section.layout.rows; row++) {
      final cy = row < grid.rowYs.length
          ? grid.rowYs[row].toInt()
          : ((section.origin.y + row * section.spacing.vertical) * scaleY)
                .toInt();

      for (int col = 0; col < section.choices.length; col++) {
        final cx = col < colXsPx.length
            ? colXsPx[col].toInt()
            : ((section.origin.x + col * section.spacing.horizontal) * scaleX)
                  .toInt();

        final x = cx - bwPx ~/ 2;
        final y = cy - bhPx ~/ 2;
        if (x >= 0 && y >= 0 && x + bwPx < mat.cols && y + bhPx < mat.rows) {
          cv.rectangle(
            mat,
            cv.Rect(x, y, bwPx, bhPx),
            cv.Scalar(0, 220, 0),
            thickness: 1,
          );
          drawn++;
        } else {
          skipped++;
        }
      }
    }
  }

  // Meta ROI'leri — MAGENTA (parlak ve dikkat çekici)
  // Her metadata bölümünün etrafına kapsayıcı bir başlık kutusu da çiziyoruz.
  for (final sec in template.metadataSections) {
    int minX = mat.cols, minY = mat.rows, maxX = 0, maxY = 0;
    bool any = false;

    // digit_grid → cols × choices.length matris
    // single_row → 1 × choices.length
    // single_column → choices.length × 1
    final int gridRows;
    final int gridCols;
    final bool digitGrid = sec.type == 'digit_grid';
    if (digitGrid) {
      gridRows = sec.choices.length;
      gridCols = sec.layout.cols;
    } else if (sec.type == 'single_column') {
      gridRows = sec.choices.length;
      gridCols = 1;
    } else {
      // single_row ve diğer her şey
      gridRows = 1;
      gridCols = sec.choices.length;
    }

    for (int row = 0; row < gridRows; row++) {
      for (int col = 0; col < gridCols; col++) {
        double rawX = (sec.origin.x + col * sec.spacing.horizontal) * scaleX;
        double rawY = (sec.origin.y + row * sec.spacing.vertical) * scaleY;
        
        final cx = grid.mapX(rawX).toInt();
        final cy = grid.mapY(rawY).toInt();
        final x = cx - bwPx ~/ 2;
        final y = cy - bhPx ~/ 2;
        if (x >= 0 && y >= 0 && x + bwPx < mat.cols && y + bhPx < mat.rows) {
          // Magenta — yüksek kontrast, turuncudan daha görünür
          cv.rectangle(
            mat,
            cv.Rect(x, y, bwPx, bhPx),
            cv.Scalar(255, 0, 255),
            thickness: 2,
          );
          if (x < minX) minX = x;
          if (y < minY) minY = y;
          if (x + bwPx > maxX) maxX = x + bwPx;
          if (y + bhPx > maxY) maxY = y + bhPx;
          any = true;
        }
      }
    }

    // Bölümü saran çerçeve + etiket
    if (any) {
      const int pad = 4;
      final fx = (minX - pad).clamp(0, mat.cols - 1);
      final fy = (minY - pad).clamp(0, mat.rows - 1);
      final fw = (maxX - minX + 2 * pad).clamp(1, mat.cols - fx);
      final fh = (maxY - minY + 2 * pad).clamp(1, mat.rows - fy);
      cv.rectangle(
        mat,
        cv.Rect(fx, fy, fw, fh),
        cv.Scalar(255, 100, 255),
        thickness: 1,
      );

      // Etiket arka planı
      final labelText = '${sec.label} (${sec.type})';
      final labelY = (fy - 6).clamp(12, mat.rows - 1);
      cv.putText(
        mat,
        labelText,
        cv.Point(fx, labelY),
        cv.FONT_HERSHEY_SIMPLEX,
        0.45,
        cv.Scalar(255, 0, 255),
        thickness: 1,
      );
    }
  }

  cv.putText(
    mat,
    'rows:${mat.rows} cols:${mat.cols} drawn:$drawn skip:$skipped sy:${scaleY.toStringAsFixed(2)}',
    cv.Point(20, 40),
    cv.FONT_HERSHEY_SIMPLEX,
    0.65,
    cv.Scalar(0, 0, 255),
    thickness: 2,
  );

  final oY = grid.rowYs.isNotEmpty ? grid.rowYs.first : 0.0;
  final spY = grid.rowYs.length >= 2
      ? (grid.rowYs.last - grid.rowYs.first) / (grid.rowYs.length - 1)
      : 0.0;
  cv.putText(
    mat,
    'OriginY:${oY.toStringAsFixed(1)}px Sp:${spY.toStringAsFixed(2)}px',
    cv.Point(20, 75),
    cv.FONT_HERSHEY_SIMPLEX,
    0.65,
    cv.Scalar(255, 0, 0),
    thickness: 2,
  );

  // 1. satır yatay çizgi — SARI
  cv.line(
    mat,
    cv.Point(80, oY.toInt()),
    cv.Point(mat.cols - 80, oY.toInt()),
    cv.Scalar(0, 255, 255),
    thickness: 2,
  );

  final bytes = cv
      .imencode(
        '.jpg',
        mat,
        params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, 85]),
      )
      .$2;
  try {
    mat.dispose();
  } catch (_) {}
  return bytes;
}

// ─── Doluluk Ölçümü ──────────────────────────────────────────────────────────

/// Adaptif threshold'lu görüntüde (THRESH_BINARY):
/// Siyah piksel (0) = dolu bölge → 1.0 - mean/255
/// Kabarcığın iç %70'ini ölç — kenar pikselleri komşu kabarcıkla çakışmasın.
double _measureFill(
  cv.Mat threshMat,
  double bxPx,
  double byPx,
  double bwPx,
  double bhPx,
) {
  // Siyah dış çerçeveyi ölçüme katmamak için çok dar bir merkez alıyoruz (0.45)
  const inner = 0.45;
  final pw = (bwPx * inner).toInt().clamp(4, threshMat.cols);
  final ph = (bhPx * inner).toInt().clamp(4, threshMat.rows);
  final px = (bxPx - pw / 2).toInt();
  final py = (byPx - ph / 2).toInt();

  if (px < 0 ||
      py < 0 ||
      px + pw > threshMat.cols ||
      py + ph > threshMat.rows) {
    return 0.0;
  }

  final roi = threshMat.region(cv.Rect(px, py, pw, ph));
  final meanVal = cv.mean(roi).val1;
  roi.dispose();
  return 1.0 - (meanVal / 255.0);
}

/// SUB-PIXEL SNAP: JSON koordinatı 1-3 piksel kaymış olabilir.
/// Hedef merkezin ±[searchRadius] piksel etrafında küçük bir tarama yapıp,
/// en yüksek dolulukla biten konumu döner. Böylece baloncuğa kenardan
/// değil tam ortasından bakmış oluruz.
double _measureFillSnapped(
  cv.Mat threshMat,
  double bxPx,
  double byPx,
  double bwPx,
  double bhPx, {
  int searchRadius = 3,
}) {
  double best = 0.0;
  // Adım: 2 piksel — performans/hassasiyet dengesi
  for (int dy = -searchRadius; dy <= searchRadius; dy += 2) {
    for (int dx = -searchRadius; dx <= searchRadius; dx += 2) {
      final f = _measureFill(threshMat, bxPx + dx, byPx + dy, bwPx, bhPx);
      if (f > best) best = f;
    }
  }
  return best;
}

// ─── Meta Okuma ──────────────────────────────────────────────────────────────
//
// Profesyonel OMR'lerde meta alanların (TC No, Öğrenci No, Sınıf...) doğru
// okunması için 3 kural uygulanır:
//
//   1) MUTLAK EŞİK   : İlk aday baloncuk min %32 dolu olmalı.
//   2) BAĞIL EŞİK    : İlk aday, 2. yüksek dolulukla arasında en az 1.6 kat
//                      fark olmalı (yoksa belirsiz → "_").
//   3) SUB-PIXEL SNAP: Her baloncuğu ±3 px arama penceresiyle ölç → JSON'daki
//                      1-2 px kayma toleransı.
//
// Bu sayede "kafasına göre" rakam üretmek yerine emin olmadığı haneleri "_"
// olarak bırakır. Kullanıcı eksik haneyi gördüğünde JSON koordinatlarını
// veya formu yeniden hizalar.

// Daha dar alan (inner=0.45) kullanıldığı için mutlak eşikler düşürüldü
const double _kMetaAbsThreshold = 0.20;
const double _kMetaRelRatio = 1.5;

/// Tek hücre için en iyi (en dolu) seçimi ve güveni döndürür.
/// Yeterli güven yoksa `null` döner.
String? _pickBestBubble(
  cv.Mat threshMat,
  List<String> choices,
  List<(double, double)> centers, // her seçim için (cx, cy) px
  double bwPx,
  double bhPx,
) {
  if (choices.isEmpty || centers.isEmpty) return null;
  final fills = <double>[];
  for (final c in centers) {
    fills.add(_measureFillSnapped(threshMat, c.$1, c.$2, bwPx, bhPx));
  }

  // İlk ve ikinci en yüksek dolulukları bul
  int bestIdx = 0;
  double best = fills[0];
  for (int i = 1; i < fills.length; i++) {
    if (fills[i] > best) {
      best = fills[i];
      bestIdx = i;
    }
  }
  double second = 0.0;
  for (int i = 0; i < fills.length; i++) {
    if (i != bestIdx && fills[i] > second) second = fills[i];
  }

  // Mutlak eşik geçilmediyse: hiç işaretlenmemiş demektir
  if (best < _kMetaAbsThreshold) return null;

  // Bağıl güven kontrolü: en yüksek, ikinciden yeterince ayrışmalı.
  // (second ≈ 0 ise sorun yok; second yüksekse ROI iki baloncuk arasında demektir.)
  if (second > 0 && best < second * _kMetaRelRatio) return null;

  return choices[bestIdx];
}

String _readMeta(
  MetadataSection section,
  cv.Mat grayMat,
  OmrTemplate template,
  double scaleX,
  double scaleY,
  _DetectedGrid grid,
) {
  final bwPx = template.bubble.width * scaleX;
  final bhPx = template.bubble.height * scaleY;

  switch (section.type) {
    case 'digit_grid':
      final buf = StringBuffer();
      for (int col = 0; col < section.layout.cols; col++) {
        final centers = <(double, double)>[];
        for (int row = 0; row < section.choices.length; row++) {
          double rawX = (section.origin.x + col * section.spacing.horizontal) * scaleX;
          double rawY = (section.origin.y + row * section.spacing.vertical) * scaleY;
          centers.add((grid.mapX(rawX), grid.mapY(rawY)));
        }
        final pick = _pickBestBubble(
          grayMat,
          section.choices,
          centers,
          bwPx,
          bhPx,
        );
        buf.write(pick ?? '_');
      }
      return buf.toString();

    case 'single_row':
      final centers = <(double, double)>[];
      for (int col = 0; col < section.choices.length; col++) {
        double rawX = (section.origin.x + col * section.spacing.horizontal) * scaleX;
        double rawY = section.origin.y * scaleY;
        centers.add((grid.mapX(rawX), grid.mapY(rawY)));
      }
      return _pickBestBubble(grayMat, section.choices, centers, bwPx, bhPx) ??
          '';

    case 'single_column':
      final centers = <(double, double)>[];
      for (int row = 0; row < section.choices.length; row++) {
        double rawX = section.origin.x * scaleX;
        double rawY = (section.origin.y + row * section.spacing.vertical) * scaleY;
        centers.add((grid.mapX(rawX), grid.mapY(rawY)));
      }
      return _pickBestBubble(grayMat, section.choices, centers, bwPx, bhPx) ??
          '';

    default:
      return '';
  }
}
