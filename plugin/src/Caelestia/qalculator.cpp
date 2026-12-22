#include "qalculator.hpp"

#include <qstringlist.h>
#include <qtconcurrentrun.h>

#include <libqalculate/qalculate.h>

#include "util/i18n.hpp"

namespace caelestia::shell {

using Qt::StringLiterals::operator""_s;
using util::i18n::mark;

QMutex Qalculator::s_calculatorMutex;

Qalculator::Qalculator(QObject* parent)
    : QObject(parent) {
    if (!CALCULATOR) {
        // Calculator constructor sets the global `calculator` pointer (CALCULATOR macro),
        // but we need to assign it to a var so compiler doesn't flag it as a leak
        static const auto* s_instance = new Calculator();
        Q_UNUSED(s_instance)
        CALCULATOR->loadExchangeRates();
        CALCULATOR->loadGlobalDefinitions();
        CALCULATOR->loadLocalDefinitions();
    }
}

QString Qalculator::eval(const QString& expr, bool printExpr) {
    if (expr.isEmpty()) {
        return {};
    }

    const auto [formatted, raw] = evaluate(expr);
    return printExpr ? formatted : raw;
}

void Qalculator::evalAsync(const QString& expr) {
    const auto gen = ++m_generation;

    if (expr.isEmpty()) {
        clearResult();
        setBusy(false);
        return;
    }

    setBusy(true);

    QtConcurrent::run([expr] {
        return evaluate(expr);
    }).then(this, [this, gen](const QPair<QString, QString>& result) {
        applyResult(gen, result);
    });
}

QString Qalculator::plainAnswer(const QString& expr) {
    const QMutexLocker locker(&s_calculatorMutex);

    EvaluationOptions eo;
    eo.mixed_units_conversion = MIXED_UNITS_CONVERSION_NONE; // 6.2 mi, not 6 mi + 376 yd
    PrintOptions po;
    po.interval_display = INTERVAL_DISPLAY_SIGNIFICANT_DIGITS;
    po.use_max_decimals = true;
    po.max_decimals = 4;
    po.use_unicode_signs = true;

    const auto text = CALCULATOR->unlocalizeExpression(expr.toStdString(), eo.parse_options);
    const std::string result = CALCULATOR->calculateAndPrint(text, 150, eo, po);
    bool bad = false;
    while (CALCULATOR->message()) {
        bad = bad || CALCULATOR->message()->type() != MESSAGE_INFORMATION;
        CALCULATOR->nextMessage();
    }
    return bad ? QString() : QString::fromStdString(result);
}

void Qalculator::answerAsync(const QString& expr) {
    QtConcurrent::run([expr] {
        return plainAnswer(expr);
    }).then(this, [this, expr](const QString& answer) {
        emit answered(expr, answer);
    });
}

void Qalculator::refreshRates() {
    const auto now = QDateTime::currentDateTime();
    if (m_ratesTried.isValid() && m_ratesTried.secsTo(now) < 3600)
        return;
    m_ratesTried = now;
    QtConcurrent::run([] {
        // (the download runs outside the lock: sums go on meanwhile)
        {
            const QMutexLocker locker(&s_calculatorMutex);
            if (CALCULATOR->checkExchangeRatesDate(1, false, false))
                return false;
        }
        CALCULATOR->fetchExchangeRates(8);
        const QMutexLocker locker(&s_calculatorMutex);
        CALCULATOR->loadExchangeRates();
        while (CALCULATOR->message())
            CALCULATOR->nextMessage();
        return true;
    }).then(this, [this](bool changed) {
        if (changed)
            emit ratesRefreshed();
    });
}

QString Qalculator::result() const {
    return m_result;
}

QString Qalculator::rawResult() const {
    return m_rawResult;
}

bool Qalculator::busy() const {
    return m_busy;
}

QPair<QString, QString> Qalculator::evaluate(const QString& expr) {
    const QMutexLocker locker(&s_calculatorMutex);

    const EvaluationOptions eo;
    PrintOptions po;
    po.interval_display = INTERVAL_DISPLAY_SIGNIFICANT_DIGITS;

    std::string parsed;
    const std::string result = CALCULATOR->calculateAndPrint(
        CALCULATOR->unlocalizeExpression(expr.toStdString(), eo.parse_options), 100, eo, po, &parsed);

    QStringList messages;
    bool hasError = false;
    bool hasWarning = false;
    while (CALCULATOR->message()) {
        const auto* msg = CALCULATOR->message();
        if (!msg->message().empty()) {
            hasError = hasError || msg->type() == MESSAGE_ERROR;
            hasWarning = hasWarning || msg->type() == MESSAGE_WARNING;
            messages << QString::fromStdString(msg->message());
        }
        CALCULATOR->nextMessage();
    }

    if (!messages.isEmpty()) {
        const auto joined = messages.join(u"; "_s);
        if (hasError)
            // TRANSLATORS: %1 = a message from Qalculate, we don't translate it
            return { mark(u"error: %1"_s, { joined }), joined };
        if (hasWarning)
            // TRANSLATORS: %1 = a message from Qalculate, we don't translate it
            return { mark(u"warning: %1"_s, { joined }), joined };
        return { joined, joined };
    }

    return { u"%1 = %2"_s.arg(parsed).arg(result), QString::fromStdString(result) };
}

void Qalculator::applyResult(quint64 gen, const QPair<QString, QString>& result) {
    if (gen != m_generation)
        return;

    const auto& [formatted, raw] = result;

    if (m_result != formatted) {
        m_result = formatted;
        emit resultChanged();
    }
    if (m_rawResult != raw) {
        m_rawResult = raw;
        emit rawResultChanged();
    }

    setBusy(false);
}

void Qalculator::clearResult() {
    if (!m_result.isEmpty()) {
        m_result.clear();
        emit resultChanged();
    }
    if (!m_rawResult.isEmpty()) {
        m_rawResult.clear();
        emit rawResultChanged();
    }
}

void Qalculator::setBusy(bool busy) {
    if (m_busy == busy)
        return;

    m_busy = busy;
    emit busyChanged();
}

} // namespace caelestia::shell
