//
//  AnnualReportShareSheet.swift
//  Starcat
//
//  预览、保存和系统分享使用同一份公开数据与同一张 PNG。个人阅读器没有截图导出路径。
//

import SwiftUI
import UniformTypeIdentifiers
import ImageIO

@MainActor enum AnnualReportCover {
    /// SwiftUI 离屏生成固定 1080×1350 封面，只写像素；不会继承个人名片的身份元数据。
    static func png(_ summary: AnnualReportPublicSummary, locale: Locale) throws -> Data {
        let renderer = ImageRenderer(content: artwork(summary, locale: locale))
        renderer.scale = 2.5
        let buffer = NSMutableData()
        guard let cgImage = renderer.cgImage,
              let destination = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        // ImageIO 会写入标准色彩空间和像素尺寸。封面不需要定位或 XMP 描述。
        let options = [kCGImageMetadataShouldExcludeGPS: true, kCGImageMetadataShouldExcludeXMP: true] as CFDictionary
        CGImageDestinationAddImage(destination, cgImage, options)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return buffer as Data
    }

    private static func artwork(_ summary: AnnualReportPublicSummary, locale: Locale) -> some View {
        let mint = Color(red: 0.61, green: 0.95, blue: 0.84)
        let metrics = AnnualReportPublicSummary.Metric.allCases.filter { summary.value(for: $0) != nil }
        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "GITHUB × STARCAT").font(.system(size: 13, weight: .semibold, design: .monospaced))
            Spacer()
            Text(verbatim: String(summary.year)).font(.system(size: 76, weight: .bold, design: .rounded))
            Text("insights.annual.title").font(.title.weight(.semibold))
            Divider().overlay(mint)
            ForEach(metrics, id: \.self) { metric in
                HStack {
                    Text(LocalizedStringKey(AnnualReportLabels.metricKeys[metric.rawValue] ?? metric.rawValue))
                    Spacer()
                    if let value = summary.value(for: metric) {
                        Text(verbatim: value.formatted(.number.locale(locale))).font(.title.bold()).foregroundStyle(mint)
                    }
                }
            }
            Spacer()
            if let coverage = summary.starCoverage {
                HStack { Text("insights.profile.starActions"); Text(verbatim: "·"); Text(LocalizedStringKey("insights.annual." + coverage)) }
            }
            if let coverage = summary.localCoverage {
                HStack { Text("insights.annual.knowledge"); Text(verbatim: "·"); Text(LocalizedStringKey("insights.annual." + coverage)) }
            }
        }
        .font(.callout).padding(32).frame(width: 432, height: 540)
        .foregroundStyle(.white)
        .background(LinearGradient(colors: [Color(red: 0.14, green: 0.15, blue: 0.25), Color(red: 0.32, green: 0.23, blue: 0.49)],
                                   startPoint: .bottomLeading, endPoint: .topTrailing))
        .environment(\.locale, locale)
    }
}

/// 保存面板与系统分享只接收已经预览的公开产物。
private struct AnnualReportFile: FileDocument, Transferable {
    static var readableContentTypes: [UTType] { [.png, .json] }
    let data: Data
    let name: String
    init(data: Data, name: String) { self.data = data; self.name = name }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.init(data: bytes, name: configuration.file.preferredFilename ?? "Starcat")
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.data }.suggestedFileName { $0.name }
    }
}

struct AnnualReportShareSheet: View {
    let report: AnnualReportSnapshot
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var metrics = Set(AnnualReportPublicSummary.Metric.allCases)
    @State private var png: Data?
    @State private var image: NSImage?
    @State private var export: AnnualReportFile?
    @State private var type: UTType = .png
    @State private var saving = false
    @State private var failed = false
    @State private var rendered: AnnualReportPublicSummary?
    private var summary: AnnualReportPublicSummary { .init(report: report, metrics: metrics) }
    private var name: String { "Starcat-\(report.key.year)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("insights.annual.publicPreview").font(.headline); Spacer(); SheetCloseButton { dismiss() } }
            Text("insights.annual.disclosure").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 22) {
                if let image, rendered == summary {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 216, height: 270)
                        .clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityLabel("insights.annual.cover")
                } else { Color.clear.frame(width: 216, height: 270) }
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(AnnualReportPublicSummary.Metric.allCases, id: \.self) { metric in
                        Toggle(LocalizedStringKey(AnnualReportLabels.metricKeys[metric.rawValue] ?? metric.rawValue),
                               isOn: Binding(get: { metrics.contains(metric) }, set: { selected in
                            if selected { metrics.insert(metric) } else { metrics.remove(metric) }
                        }))
                    }
                }
            }
            if failed { Text("error.loadFailed").foregroundStyle(.secondary) }
            HStack {
                Button {
                    if let png { save(png, as: .png) }
                } label: {
                    HStack(spacing: 4) { Text("action.save"); Text(verbatim: "PNG") }
                }.disabled(png == nil || rendered != summary)
                Button {
                    do { try save(JSONEncoder().encode(summary), as: .json) } catch { failed = true }
                } label: {
                    HStack(spacing: 4) { Text("action.save"); Text(verbatim: "JSON") }
                }.disabled(rendered != summary || image == nil)
                Spacer()
                if let png, let image, rendered == summary {
                    ShareLink(item: AnnualReportFile(data: png, name: name + ".png"),
                              preview: SharePreview(name, image: Image(nsImage: image))) {
                        Label("repo.share.button.label", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .padding(22).frame(minWidth: 510)
        .task(id: summary) {
            do {
                let selected = summary
                let bytes = try AnnualReportCover.png(selected, locale: locale)
                png = bytes; image = NSImage(data: bytes); rendered = selected; failed = false
            } catch { png = nil; image = nil; rendered = nil; failed = true }
        }
        .fileExporter(isPresented: $saving, document: export, contentType: type, defaultFilename: name) { result in
            if case let .failure(error) = result, (error as NSError).code != NSUserCancelledError { failed = true }
        }
    }

    private func save(_ bytes: Data, as kind: UTType) {
        type = kind; export = AnnualReportFile(data: bytes, name: name + "." + (kind.preferredFilenameExtension ?? "")); saving = true
    }
}
