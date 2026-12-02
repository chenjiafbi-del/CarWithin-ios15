//
//  QRCodeView.swift
//  DashCast
//
//  Renders the receiver URL as a QR code so a TV browser can be opened by
//  pointing a phone camera at the screen. CoreImage only, no third-party code.
//
import UIKit
import CoreImage

final class QRCodeView: UIView {
    private let imageView = UIImageView()
    private let promptLabel = UILabel()
    private var currentText: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        backgroundColor = UIColor.secondarySystemBackground
        layer.cornerRadius = 14
        layer.borderWidth = 1
        layer.borderColor = UIColor.separator.cgColor
        clipsToBounds = true

        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.backgroundColor = .white
        imageView.layer.cornerRadius = 6
        imageView.clipsToBounds = true
        addSubview(imageView)

        promptLabel.text = "启动后这里会出现二维码"
        promptLabel.font = .preferredFont(forTextStyle: .footnote)
        promptLabel.textColor = .secondaryLabel
        promptLabel.textAlignment = .center
        promptLabel.numberOfLines = 2
        promptLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(promptLabel)

        NSLayoutConstraint.activate([
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            imageView.bottomAnchor.constraint(equalTo: promptLabel.topAnchor, constant: -8),
            imageView.widthAnchor.constraint(equalTo: imageView.heightAnchor),
            imageView.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
            promptLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            promptLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            promptLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)
        ])
        setNeedsLayout()
    }

    func update(url: String?) {
        guard let url, url != currentText else { return }
        currentText = url
        if let url, let image = QRCodeView.makeQRCode(url) {
            imageView.image = image
            imageView.isHidden = false
            promptLabel.text = url
        } else {
            imageView.image = nil
            imageView.isHidden = true
            promptLabel.text = "启动后这里会出现二维码"
        }
    }

    static func makeQRCode(_ string: String, scale: CGFloat = 8) -> UIImage? {
        let data = Data(string.utf8)
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext(options: nil)
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}