// The widget's copy, ported key for key from sdk/react-native/src/theme.ts (the reason_* keys are camelCase here): the
// en/ru catalog picked from the device locale (or the locale option), falling back to en. A Swift table instead of
// .strings, so there's no bundle lookup at runtime. Platform-free, so the catalog is tested under swift test on macOS too.

import Foundation
import ShotikSupport

public struct SupportCopy: Sendable, Equatable {
    public var title, greeting, online, connecting, offline, queuedN, error, retry, newMessage, placeholder, send, close, back, attach, photo, screenshot,
        cancel, remove, sending, queued, sent, delivered, seen, failed, ai, team, you, talk, handedOff, resolved, person, typing, open, unreadN: String
    public var consent, consentAllow, consentPerson, actionPending, actionDone, actionFailed, friction, frictionClose, csatAsk, csatYes, csatNo, csatComment,
        csatThanks: String
    public var subscription, renews, ends, trialEnds, ended, manage, restore, redeem, refund, cancelSub, reasonTitle, reasonTooExpensive, reasonNotUsing,
        reasonBug, reasonMistake, reasonOther, skip, cancelIn, offerTitle, continueCancel, offerDraft, refundHelp, chatWithUs, rateApp, rateThisApp: String
    public var deleteData, deleteConfirm, deleteBtn, deleted, deletePending: String

    public static let en = SupportCopy(
        title: "Support", greeting: "How can we help?", online: "Online", connecting: "Connecting", offline: "Offline", queuedN: "{n} queued",
        error: "Couldn't connect", retry: "Retry", newMessage: "New message", placeholder: "Message", send: "Send", close: "Close", back: "Back",
        attach: "Attach", photo: "Photo", screenshot: "Screenshot", cancel: "Cancel", remove: "Remove", sending: "Sending", queued: "Will send when you're back online", sent: "Sent",
        delivered: "Delivered", seen: "Seen", failed: "Not sent · Retry", ai: "AI", team: "Team", you: "You", talk: "Talk to a person",
        handedOff: "A person will reply", resolved: "Resolved", person: "Person", typing: "{who} is typing", open: "Open support", unreadN: "{n} unread",
        consent: "Replies may be drafted by AI and checked by the team.", consentAllow: "Allow", consentPerson: "Only a person", actionPending: "In progress",
        actionDone: "Done", actionFailed: "Didn't work", friction: "Something wrong? Write to us", frictionClose: "Not now", csatAsk: "Did this help?",
        csatYes: "Yes", csatNo: "No", csatComment: "What went wrong? (optional)", csatThanks: "Thanks for the feedback",
        subscription: "Subscription", renews: "Renews {date}", ends: "Ends {date}", trialEnds: "Trial ends {date}", ended: "Ended", manage: "Manage subscription",
        restore: "Restore purchases", redeem: "Redeem code", refund: "Request a refund", cancelSub: "Cancel subscription", reasonTitle: "Why are you cancelling?",
        reasonTooExpensive: "Too expensive", reasonNotUsing: "Not using it enough", reasonBug: "Something doesn't work", reasonMistake: "Subscribed by mistake",
        reasonOther: "Something else", skip: "Skip", cancelIn: "Cancel in {store}", offerTitle: "Another option", continueCancel: "Continue to cancel",
        offerDraft: "I'd like this offer: {label}", refundHelp: "A restore or a quick chat often fixes it.", chatWithUs: "Chat with us", rateApp: "Rate {app}",
        rateThisApp: "Rate the app",
        deleteData: "Delete my data", deleteConfirm: "Delete your chats and app usage data? This can't be undone.", deleteBtn: "Delete",
        deleted: "Your data is deleted.", deletePending: "We'll finish deleting when you're back online.")

    public static let ru = SupportCopy(
        title: "Поддержка", greeting: "Чем помочь?", online: "В сети", connecting: "Подключаемся", offline: "Нет сети", queuedN: "В очереди: {n}",
        error: "Не удалось подключиться", retry: "Повторить", newMessage: "Новое сообщение", placeholder: "Сообщение", send: "Отправить", close: "Закрыть",
        back: "Назад", attach: "Прикрепить", photo: "Фото", screenshot: "Снимок экрана", cancel: "Отмена", remove: "Убрать", sending: "Отправляется",
        queued: "Отправим, когда появится связь", sent: "Отправлено", delivered: "Доставлено", seen: "Прочитано", failed: "Не отправлено · Повторить", ai: "ИИ", team: "Команда",
        you: "Вы", talk: "Позвать человека", handedOff: "Ответит человек", resolved: "Решено", person: "Человек", typing: "{who} печатает",
        open: "Открыть поддержку", unreadN: "Непрочитанных: {n}",
        consent: "Ответы может готовить ИИ, команда их проверяет.", consentAllow: "Разрешить", consentPerson: "Только человек", actionPending: "Выполняется",
        actionDone: "Готово", actionFailed: "Не получилось", friction: "Что-то не так? Напишите нам", frictionClose: "Не сейчас", csatAsk: "Это помогло?",
        csatYes: "Да", csatNo: "Нет", csatComment: "Что пошло не так? (необязательно)", csatThanks: "Спасибо за отзыв",
        subscription: "Подписка", renews: "Продлится {date}", ends: "Закончится {date}", trialEnds: "Пробный период до {date}", ended: "Закончилась",
        manage: "Управлять подпиской", restore: "Восстановить покупки", redeem: "Ввести код", refund: "Запросить возврат", cancelSub: "Отменить подписку",
        reasonTitle: "Почему отменяете?", reasonTooExpensive: "Слишком дорого", reasonNotUsing: "Редко пользуюсь", reasonBug: "Что-то не работает",
        reasonMistake: "Подписка оформлена по ошибке", reasonOther: "Другое", skip: "Пропустить", cancelIn: "Отменить в {store}", offerTitle: "Есть другой вариант",
        continueCancel: "Продолжить отмену", offerDraft: "Хочу это предложение: {label}", refundHelp: "Часто помогает восстановление покупок или чат с нами.",
        chatWithUs: "Написать нам", rateApp: "Оценить {app}", rateThisApp: "Оценить приложение",
        deleteData: "Удалить мои данные", deleteConfirm: "Удалить ваши переписки и данные об использовании приложения? Это нельзя отменить.", deleteBtn: "Удалить",
        deleted: "Ваши данные удалены.", deletePending: "Удалим, когда появится сеть.")

    public static let catalogs: [String: SupportCopy] = ["en": en, "ru": ru]

    public static func forLocale(_ locale: String?) -> SupportCopy {
        let tag = locale ?? Locale.preferredLanguages.first ?? "en"
        return catalogs[String(tag.prefix(2)).lowercased()] ?? en
    }

    func receipt(_ r: Receipt) -> String {
        switch r {
        case .sending: return sending
        case .queued: return queued
        case .failed: return failed
        case .sent: return sent
        case .delivered: return delivered
        case .seen: return seen
        }
    }

    func reason(_ r: CancelReason) -> String {
        switch r {
        case .tooExpensive: return reasonTooExpensive
        case .notUsing: return reasonNotUsing
        case .bug: return reasonBug
        case .mistake: return reasonMistake
        case .other: return reasonOther
        }
    }
}

func fill(_ s: String, _ v: [String: String]) -> String {
    var out = s
    for (k, x) in v { out = out.replacingOccurrences(of: "{" + k + "}", with: x) }
    return out
}
