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
        VStack(spacing: 16) {
            HStack {
                Button(tr("关闭")) { dismiss() }
                Spacer()
                Button(tr("保存封面")) {
                    guard let image, !saving else { return }
                    saving = true
                    Task { await save(image) }
                }.disabled(image == nil || saving)
            }
            if !message.isEmpty {
                Text(message)
            }
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else if message.isEmpty {
                ProgressView()
            }
            Spacer()
        }.padding().task(id: card.id) {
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
