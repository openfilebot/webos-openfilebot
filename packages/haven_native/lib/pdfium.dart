/// A small part of PDFium's public C API: open a document in memory and draw its pages.
///
/// Optional. `libpdfium.so` is bundled only when the builder supplies it. PDFium keeps global state
/// and is not thread-safe, so everything here must be used from one isolate.
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'haven_native.dart';

typedef PdfPageSize = ({double width, double height});
typedef PdfBitmap = ({int width, int height, Uint8List bgra});

final class PdfDocument {
  PdfDocument._(this._api, this._data, this._handle, this.pages);

  final _Pdfium _api;
  final Pointer<Uint8> _data;
  final Pointer<Void> _handle;

  /// Page sizes in points.
  final List<PdfPageSize> pages;
  bool _closed = false;

  /// Whether this build includes PDFium. Safe from any isolate: it does not start the library.
  static final bool isBundled = () {
    try {
      DynamicLibrary.open('libpdfium.so');
      return true;
    } on ArgumentError {
      return false;
    }
  }();

  static PdfDocument open(Uint8List bytes) {
    final api = _Pdfium.load();
    if (api == null) throw const NativeFailure('libpdfium.so is not part of this build');
    // PDFium reads from this buffer for as long as the document is open.
    final data = malloc<Uint8>(bytes.length);
    data.asTypedList(bytes.length).setAll(0, bytes);
    final handle = api.loadDocument(data, bytes.length, nullptr);
    if (handle == nullptr) {
      malloc.free(data);
      throw NativeFailure('PDFium could not open the document (${api.lastError()})');
    }
    final width = calloc<Double>();
    final height = calloc<Double>();
    try {
      final count = api.pageCount(handle);
      return PdfDocument._(api, data, handle, [
        for (var i = 0; i < count; i++)
          if (api.pageSize(handle, i, width, height) != 0 && width.value > 0 && height.value > 0)
            (width: width.value, height: height.value)
          else
            (width: 595, height: 842), // A4, so the page count stays right.
      ]);
    } finally {
      calloc
        ..free(width)
        ..free(height);
    }
  }

  /// Draws page [index] on white, [width] pixels wide.
  PdfBitmap render(int index, int width) {
    if (_closed) throw const NativeFailure('The document is closed');
    final size = pages[index];
    final height = (width * size.height / size.width).round().clamp(1, 8192);
    final stride = width * 4;
    final page = _api.loadPage(_handle, index);
    if (page == nullptr) throw NativeFailure('Page ${index + 1} could not be read');
    final pixels = malloc<Uint8>(stride * height);
    var bitmap = nullptr.cast<Void>();
    try {
      bitmap = _api.createBitmap(width, height, _bgra, pixels, stride);
      if (bitmap == nullptr) throw const NativeFailure('No memory for the page');
      _api
        ..fill(bitmap, 0, 0, width, height, 0xffffffff)
        ..render(bitmap, page, 0, 0, width, height, 0, _drawAnnotations);
      return (
        width: width,
        height: height,
        bgra: Uint8List.fromList(pixels.asTypedList(stride * height)),
      );
    } finally {
      if (bitmap != nullptr) _api.destroyBitmap(bitmap);
      malloc.free(pixels);
      _api.closePage(page);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _api.closeDocument(_handle);
    malloc.free(_data);
  }

  static const _bgra = 4;
  static const _drawAnnotations = 1;
}

final class _Pdfium {
  _Pdfium._(DynamicLibrary lib)
      : _init = lib.lookupFunction<Void Function(), void Function()>('FPDF_InitLibrary'),
        lastError =
            lib.lookupFunction<UnsignedLong Function(), int Function()>('FPDF_GetLastError'),
        loadDocument = lib.lookupFunction<
            Pointer<Void> Function(Pointer<Uint8>, Int, Pointer<Char>),
            Pointer<Void> Function(Pointer<Uint8>, int, Pointer<Char>)>('FPDF_LoadMemDocument'),
        closeDocument = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('FPDF_CloseDocument'),
        pageCount = lib.lookupFunction<Int Function(Pointer<Void>), int Function(Pointer<Void>)>(
            'FPDF_GetPageCount'),
        pageSize = lib.lookupFunction<
            Int Function(Pointer<Void>, Int, Pointer<Double>, Pointer<Double>),
            int Function(
                Pointer<Void>, int, Pointer<Double>, Pointer<Double>)>('FPDF_GetPageSizeByIndex'),
        loadPage = lib.lookupFunction<Pointer<Void> Function(Pointer<Void>, Int),
            Pointer<Void> Function(Pointer<Void>, int)>('FPDF_LoadPage'),
        closePage = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('FPDF_ClosePage'),
        createBitmap = lib.lookupFunction<
            Pointer<Void> Function(Int, Int, Int, Pointer<Uint8>, Int),
            Pointer<Void> Function(
                int, int, int, Pointer<Uint8>, int)>('FPDFBitmap_CreateEx'),
        destroyBitmap = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('FPDFBitmap_Destroy'),
        fill = lib.lookupFunction<
            Void Function(Pointer<Void>, Int, Int, Int, Int, UnsignedLong),
            void Function(Pointer<Void>, int, int, int, int, int)>('FPDFBitmap_FillRect'),
        render = lib.lookupFunction<
            Void Function(Pointer<Void>, Pointer<Void>, Int, Int, Int, Int, Int, Int),
            void Function(
                Pointer<Void>, Pointer<Void>, int, int, int, int, int, int)>('FPDF_RenderPageBitmap');

  static _Pdfium? _loaded;
  static bool _tried = false;

  static _Pdfium? load() {
    if (_tried) return _loaded;
    _tried = true;
    try {
      _loaded = _Pdfium._(DynamicLibrary.open('libpdfium.so')).._init();
    } on ArgumentError {
      _loaded = null; // Not bundled, or a build without these functions.
    }
    return _loaded;
  }

  final void Function() _init;
  final int Function() lastError;
  final Pointer<Void> Function(Pointer<Uint8>, int, Pointer<Char>) loadDocument;
  final void Function(Pointer<Void>) closeDocument;
  final int Function(Pointer<Void>) pageCount;
  final int Function(Pointer<Void>, int, Pointer<Double>, Pointer<Double>) pageSize;
  final Pointer<Void> Function(Pointer<Void>, int) loadPage;
  final void Function(Pointer<Void>) closePage;
  final Pointer<Void> Function(int, int, int, Pointer<Uint8>, int) createBitmap;
  final void Function(Pointer<Void>) destroyBitmap;
  final void Function(Pointer<Void>, int, int, int, int, int) fill;
  final void Function(Pointer<Void>, Pointer<Void>, int, int, int, int, int, int) render;
}
