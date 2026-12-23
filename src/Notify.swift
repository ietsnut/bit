import Intents
import UIKit
import UserNotifications

/// Turns each push into a message from Claude or Codex, so the notification shows that agent's icon.
final class Notify: UNNotificationServiceExtension {
    override func didReceive(_ request: UNNotificationRequest, withContentHandler done: @escaping (UNNotificationContent) -> Void) {
        let content = request.content
        let agent = content.userInfo["agent"] as? String ?? "claude"
        let session = content.userInfo["session"] as? String ?? content.threadIdentifier
        let name = ["codex": "Codex", "antigravity": "Antigravity", "pi": "Pi"][agent] ?? "Claude"
        let image = UIImage(named: agent).flatMap { square($0).pngData() }.map(INImage.init(imageData:))
        let sender = INPerson(personHandle: INPersonHandle(value: agent, type: .unknown), nameComponents: nil, displayName: name, image: image, contactIdentifier: nil, customIdentifier: agent)
        let intent = INSendMessageIntent(recipients: nil, outgoingMessageType: .outgoingMessageText, content: content.body,
                                         speakableGroupName: INSpeakableString(spokenPhrase: content.title), conversationIdentifier: session,
                                         serviceName: nil, sender: sender, attachments: nil)
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        interaction.donate { _ in
            done((try? content.updating(from: intent)) ?? content)
        }
    }

    /// The badges are wide; notifications want a square, so center it on the badge's own color.
    private func square(_ image: UIImage) -> UIImage {
        let side = max(image.size.width, image.size.height)
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
            image.draw(in: CGRect(x: (side - image.size.width) / 2, y: (side - image.size.height) / 2, width: image.size.width, height: image.size.height))
        }
    }
}
