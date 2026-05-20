import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui';
import 'package:opencv_dart/opencv_dart.dart' as cv;

void omrProcessor(SendPort sendPort) {
  final receivePort = ReceivePort();
  sendPort.send(receivePort.sendPort);

  receivePort.listen((message) {
    if (message is Map<String, dynamic>) {
      try {
        final action = message['action'] as String?;

        if (action == 'warp_stream') {
          final warpedBytes = _warpStreamAndThreshold(
            message['bytes'] as Uint8List,
            message['width'] as int,
            message['height'] as int,
            message['bytesPerRow'] as int,
            message['corners'] as List<Offset>,
          );
          sendPort.send({'action': 'warp_result', 'bytes': warpedBytes});
          return;
        }

        if (action == 'warp') {
          final imageBytes = message['imageBytes'] as Uint8List;
          final normalizedCorners =
              message['normalizedCorners'] as List<Offset>;
          final warpedJpg = _warpAndThreshold(imageBytes, normalizedCorners);
          sendPort.send({'action': 'warp_result', 'bytes': warpedJpg});
          return;
        }

        if (action == 'warp_multi') {
          final frames = message['frames'] as List<dynamic>;
          final warpedList = <Uint8List>[];
          for (final frame in frames) {
            final f = frame as Map<String, dynamic>;
            try {
              final w = _warpStreamAndThreshold(
                f['bytes'] as Uint8List,
                f['width'] as int,
                f['height'] as int,
                f['bytesPerRow'] as int,
                f['corners'] as List<Offset>,
              );
              warpedList.add(w);
            } catch (_) {}
          }
          if (warpedList.isNotEmpty) {
            sendPort.send({
              'action': 'warp_multi_result',
              'frames': warpedList,
            });
          }
          return;
        }

        if (action == 'stream') {
          final bytes = message['bytes'] as Uint8List;
          final width = message['width'] as int;
          final height = message['height'] as int;
          final bytesPerRow = message['bytesPerRow'] as int;

          final result = _processFrame(bytes, width, height, bytesPerRow);

          sendPort.send({
            'corners': result.corners,
            'isAligned': result.corners.length == 4,
            'brightness': result.brightness,
            'coverage': result.coverage,
            'blurVariance': result.blurVariance,
          });
        }
      } catch (e) {
        print('Isolate Map Parse Error: $e');
        sendPort.send({
          'corners': <Offset>[],
          'isAligned': false,
          'brightness': 0.0,
          'coverage': 0.0,
          'blurVariance': 0.0,
        });
      }
    }
  });
}

({List<Offset> corners, double brightness, double coverage, double blurVariance}) _processFrame(
  Uint8List yPlaneBytes,
  int width,
  int height,
  int bytesPerRow,
) {
  try {
    final rawMat = cv.Mat.fromList(
      height,
      bytesPerRow,
      cv.MatType.CV_8UC1,
      yPlaneBytes.toList(),
    );
    final mat = rawMat.region(cv.Rect(0, 0, width, height));

    final brightness = cv.mean(mat).val1;

    // --- Bulanıklık ve Düşük Çözünürlük Tespiti (Variance of Laplacian) ---
    final laplacian = cv.laplacian(mat, cv.MatType.CV_64F);
    final meanStd = cv.meanStdDev(laplacian);
    final blurVariance = meanStd.$2.val1 * meanStd.$2.val1;
    laplacian.dispose();
    meanStd.$1.dispose();
    meanStd.$2.dispose();

    final blurred = cv.gaussianBlur(mat, (7, 7), 0);
    final edges = cv.canny(blurred, 75, 200);
    final kernel = cv.Mat.ones(3, 3, cv.MatType.CV_8UC1);
    final dilated = cv.dilate(edges, kernel);

    final contoursInfo = cv.findContours(
      dilated,
      cv.RETR_EXTERNAL,
      cv.CHAIN_APPROX_SIMPLE,
    );
    final contours = contoursInfo.$1;

    cv.VecPoint? largestContour;
    double maxArea = 0;
    double coverageRatio = 0.0;
    final totalArea = width * height;

    for (var i = 0; i < contours.length; i++) {
      final contour = contours[i];
      final area = cv.contourArea(contour);

      if (area > (totalArea * 0.05) && area > maxArea) {
        final peri = cv.arcLength(contour, true);
        final approx = cv.approxPolyDP(contour, 0.02 * peri, true);

        if (approx.length == 4) {
          maxArea = area;
          largestContour = approx;
          coverageRatio = area / totalArea;
        }
      }
    }

    List<Offset> points = [];
    if (largestContour != null) {
      for (var pt in largestContour) {
        points.add(Offset(pt.x.toDouble(), pt.y.toDouble()));
      }
    }

    try {
      kernel.dispose();
      dilated.dispose();
      rawMat.dispose();
      mat.dispose();
      blurred.dispose();
      edges.dispose();
    } catch (_) {}

    return (corners: points, brightness: brightness, coverage: coverageRatio, blurVariance: blurVariance);
  } catch (e) {
    print('OpenCV Isolate Error: $e');
    return (corners: <Offset>[], brightness: 0.0, coverage: 0.0, blurVariance: 0.0);
  }
}

// Order points: Top-Left, Top-Right, Bottom-Right, Bottom-Left
List<cv.Point2f> _orderPoints(List<cv.Point2f> pts) {
  if (pts.length != 4) return pts;

  pts.sort((a, b) => (a.x + a.y).compareTo(b.x + b.y));
  final tl = pts[0];
  final br = pts[3];

  final remaining = [pts[1], pts[2]];
  remaining.sort((a, b) => (a.x - a.y).compareTo(b.x - b.y));
  final tr = remaining[1];
  final bl = remaining[0];

  return [tl, tr, br, bl];
}

Uint8List _warpStreamAndThreshold(
  Uint8List yPlaneBytes,
  int width,
  int height,
  int bytesPerRow,
  List<Offset> corners,
) {
  try {
    // 1. Ham (landscape) mat oluştur
    final rawMat = cv.Mat.fromList(
      height,
      bytesPerRow,
      cv.MatType.CV_8UC1,
      yPlaneBytes.toList(),
    );
    final mat = rawMat.region(cv.Rect(0, 0, width, height));

    // 2. Corners zaten ham landscape koordinatlarında.
    // Doğrudan warp uygula, sonra portrait'e döndür.
    List<cv.Point2f> srcPoints = corners
        .map((c) => cv.Point2f(c.dx, c.dy))
        .toList();
    srcPoints = _orderPoints(srcPoints);

    // 3. Hedef: A4 landscape boyut (döndürmeden önce)
    const double dstWidth = 1414;
    const double dstHeight = 1000;

    final dstPoints = [
      cv.Point2f(0, 0),
      cv.Point2f(dstWidth, 0),
      cv.Point2f(dstWidth, dstHeight),
      cv.Point2f(0, dstHeight),
    ];

    final srcVec = cv.VecPoint.fromList(
      srcPoints.map((p) => cv.Point(p.x.toInt(), p.y.toInt())).toList(),
    );
    final dstVec = cv.VecPoint.fromList(
      dstPoints.map((p) => cv.Point(p.x.toInt(), p.y.toInt())).toList(),
    );

    final transformMatrix = cv.getPerspectiveTransform(srcVec, dstVec);

    // 4. Warp uygula (landscape sonuç)
    final warpedLandscape = cv.warpPerspective(mat, transformMatrix, (
      dstWidth.toInt(),
      dstHeight.toInt(),
    ));

    // 5. Sonucu 90 derece döndür → Portrait A4 (1000x1414)
    final warpedPortrait = cv.rotate(warpedLandscape, cv.ROTATE_90_CLOCKWISE);

    // 6. Hafif blur ile gürültüyü azalt, ama threshold YOK
    // (Yazılar net okunabilsin; OMR aşamasında ayrıca threshold uygulanacak)
    final resultBytes = cv
        .imencode(
          ".jpg",
          warpedPortrait,
          params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, 95]),
        )
        .$2;

    try {
      rawMat.dispose();
      mat.dispose();
      srcVec.dispose();
      dstVec.dispose();
      transformMatrix.dispose();
      warpedLandscape.dispose();
      warpedPortrait.dispose();
    } catch (_) {}

    return resultBytes;
  } catch (e) {
    print('Warp Stream Error: $e');
    return yPlaneBytes;
  }
}

Uint8List _warpAndThreshold(
  Uint8List imageBytes,
  List<Offset> normalizedCorners,
) {
  try {
    // 1. JPEG bytes'i Mat nesnesine çevir (Renkli)
    final mat = cv.imdecode(imageBytes, cv.IMREAD_COLOR);

    // 2. Noktaları gerçek resim boyutuna göre ölçekle
    List<cv.Point2f> srcPoints = normalizedCorners.map((c) {
      return cv.Point2f(c.dx * mat.cols, c.dy * mat.rows);
    }).toList();

    srcPoints = _orderPoints(srcPoints);

    // 3. Hedef A4 boyutu (Örn: 1000x1414 piksel)
    const double dstWidth = 1000;
    const double dstHeight = 1414;

    final dstPoints = [
      cv.Point(0, 0),
      cv.Point(dstWidth.toInt(), 0),
      cv.Point(dstWidth.toInt(), dstHeight.toInt()),
      cv.Point(0, dstHeight.toInt()),
    ];

    final srcVec = cv.VecPoint.fromList(
      srcPoints.map((p) => cv.Point(p.x.toInt(), p.y.toInt())).toList(),
    );
    final dstVec = cv.VecPoint.fromList(dstPoints);

    // 4. Transform Matrix hesapla
    final transformMatrix = cv.getPerspectiveTransform(srcVec, dstVec);

    // 5. Warp uygula
    final warpedMat = cv.warpPerspective(mat, transformMatrix, (
      dstWidth.toInt(),
      dstHeight.toInt(),
    ));

    // 6. Siyah Beyaz (Grayscale) yap
    final grayMat = cv.cvtColor(warpedMat, cv.COLOR_BGR2GRAY);

    // 7. Adaptive Threshold (Gölgeleri yok et)
    final threshMat = cv.adaptiveThreshold(
      grayMat,
      255,
      cv.ADAPTIVE_THRESH_GAUSSIAN_C,
      cv.THRESH_BINARY,
      11,
      2,
    );

    // 8. Sonucu JPEG formatına geri çevir
    final resultBytes = cv.imencode(".jpg", threshMat).$2;

    try {
      mat.dispose();
      srcVec.dispose();
      dstVec.dispose();
      transformMatrix.dispose();
      warpedMat.dispose();
      grayMat.dispose();
      threshMat.dispose();
    } catch (_) {}

    return resultBytes;
  } catch (e) {
    print('Warp Error: $e');
    return imageBytes; // Hata durumunda orijinali döndür
  }
}
