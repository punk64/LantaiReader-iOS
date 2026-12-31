import Photos
import SwiftUI

struct CoverPreview: View {
    let card: Card
    let account: Account
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var message = ""
    @State private var saving = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if !message.isEmpty {
                    Text(message)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(message == tr("已保存") ? Color.gold : .secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.panel, in: Capsule())
                        .overlay(Capsule().stroke(Color.secondary.opacity(0.22)))
                }
                Spacer(minLength: 0)
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.2)))
                        .shadow(color: .black.opacity(0.24), radius: 12, y: 6)
                } else if message.isEmpty {
                    ProgressView()
                        .tint(Color.gold)
                }
                Spacer(minLength: 0)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.paper)
            .navigationTitle(card.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(tr("关闭")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(tr("保存封面")) {
                        guard let image, !saving else { return }
                        saving = true
                        Task { await save(image) }
                    }
                    .foregroundStyle(image == nil || saving ? .secondary : Color.gold)
                    .disabled(image == nil || saving)
                }
            }
            .task(id: card.id) {
                image = nil
                message = ""
                do {
                    guard card.safe, !account.offline else { throw Failure.invalid }
                    let data = try await account.session.request("api/v1/books/\(card.id)/thumbnail")
                    guard let cover = UIImage(data: data) else { throw Failure.invalid }
                    image = cover
                } catch {
                    message = error.localizedDescription
                }
            }
        }
    }

    private func save(_ cover: UIImage) async {
        defer { saving = false }
        message = ""
        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else {
            message = tr("未获相册添加权限")
            return
        }
        do {
            try account.session.check(account.store)
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: cover)
            }
            message = tr("已保存")
        } catch {
            message = tr("封面保存失败")
        }
    }
}
