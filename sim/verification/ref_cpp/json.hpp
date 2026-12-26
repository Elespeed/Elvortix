#pragma once

#include <cstdint>
#include <fstream>
#include <iterator>
#include <map>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

namespace ref {

struct Number { std::string token; };

struct Json {
    using Array = std::vector<Json>;
    using Object = std::map<std::string, Json>;
    std::variant<std::nullptr_t, bool, Number, std::string, Array, Object> data;

    template<typename T> const T& as() const {
        if (const auto* value = std::get_if<T>(&data)) return *value;
        throw std::runtime_error("unexpected JSON value type");
    }

    const Json* find(const std::string& key) const {
        const auto& object = as<Object>();
        auto it = object.find(key);
        return it == object.end() ? nullptr : &it->second;
    }

    const Json& at(const std::string& key) const {
        if (const auto* value = find(key)) return *value;
        throw std::runtime_error("missing field: " + key);
    }
};

inline int digit(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return 16;
}

inline uint64_t unsigned_number(std::string_view token, uint64_t max, unsigned base = 10) {
    if (token.substr(0, 2) == "0x" || token.substr(0, 2) == "0X") {
        token.remove_prefix(2);
        base = 16;
    }
    if (token.empty()) throw std::runtime_error("empty integer");
    uint64_t value = 0;
    for (char c : token) {
        unsigned d = digit(c);
        if (d >= base || d > max || value > (max - d) / base)
            throw std::runtime_error("invalid or out-of-range integer: " + std::string(token));
        value = value * base + d;
    }
    return value;
}

inline uint64_t number(const Json& value, uint64_t max = UINT64_MAX) {
    if (const auto* str = std::get_if<std::string>(&value.data)) return unsigned_number(*str, max);
    return unsigned_number(value.as<Number>().token, max);
}

inline std::string quote(std::string_view str) {
    std::string result = "\"";
    constexpr char hex[] = "0123456789abcdef";
    for (unsigned char c : str) {
        if (c < 32) {
            result += "\\u00";
            result += hex[c >> 4];
            result += hex[c & 15];
        } else {
            if (c == '"' || c == '\\') result += '\\';
            result += char(c);
        }
    }
    return result + '"';
}

class JsonParser {
public:
    explicit JsonParser(std::string_view input) : input_(input) {}
    Json parse() {
        auto result = value(0);
        whitespace();
        if (pos_ != input_.size()) fail("trailing input");
        return result;
    }

private:
    std::string_view input_;
    size_t pos_ = 0;

    [[noreturn]] void fail(const std::string& message) const {
        throw std::runtime_error("JSON byte " + std::to_string(pos_) + ": " + message);
    }

    char peek() const { return pos_ == input_.size() ? '\0' : input_[pos_]; }
    bool take(char c) {
        if (peek() != c) return false;
        ++pos_;
        return true;
    }
    void expect(char c) {
        if (!take(c)) fail(std::string("expected '") + c + "'");
    }
    void whitespace() {
        while (peek() == ' ' || peek() == '\r' || peek() == '\n' || peek() == '\t') ++pos_;
    }
    bool decimal() const { return peek() >= '0' && peek() <= '9'; }

    Json value(unsigned depth) {
        if (depth > 64) fail("nesting exceeds 64");
        whitespace();
        switch (peek()) {
        case '{': {
            ++pos_;
            Json::Object result;
            whitespace();
            if (take('}')) return {result};
            do {
                whitespace();
                auto key = string();
                whitespace();
                expect(':');
                auto member = value(depth + 1);
                if (!result.emplace(key, std::move(member)).second) fail("duplicate key: " + key);
                whitespace();
            } while (take(','));
            expect('}');
            return {std::move(result)};
        }
        case '[': {
            ++pos_;
            Json::Array result;
            whitespace();
            if (take(']')) return {result};
            do {
                result.push_back(value(depth + 1));
                whitespace();
            } while (take(','));
            expect(']');
            return {std::move(result)};
        }
        case '"': return {string()};
        case 't': literal("true"); return {true};
        case 'f': literal("false"); return {false};
        case 'n': literal("null"); return {nullptr};
        default: return {parse_number()};
        }
    }

    void literal(std::string_view token) {
        if (input_.substr(pos_, token.size()) != token) fail("invalid literal");
        pos_ += token.size();
    }

    Number parse_number() {
        auto start = pos_;
        take('-');
        if (!decimal()) fail("expected value");
        if (!take('0')) while (decimal()) ++pos_;
        if (take('.')) {
            if (!decimal()) fail("expected fraction");
            while (decimal()) ++pos_;
        }
        if (take('e') || take('E')) {
            if (!take('+')) take('-');
            if (!decimal()) fail("expected exponent");
            while (decimal()) ++pos_;
        }
        return {std::string(input_.substr(start, pos_ - start))};
    }

    uint32_t code_unit() {
        uint32_t result = 0;
        for (int i = 0; i < 4; ++i) {
            auto d = digit(peek());
            if (d == 16) fail("invalid Unicode escape");
            ++pos_;
            result = result * 16 + d;
        }
        return result;
    }

    void unicode(std::string& result) {
        auto cp = code_unit();
        if (cp >= 0xd800 && cp <= 0xdbff) {
            literal("\\u");
            auto low = code_unit();
            if (low < 0xdc00 || low > 0xdfff) fail("invalid low surrogate");
            cp = 0x10000 + ((cp - 0xd800) << 10) + (low - 0xdc00);
        } else if (cp >= 0xdc00 && cp <= 0xdfff) {
            fail("unexpected low surrogate");
        }
        if (cp < 0x80) {
            result += char(cp);
            return;
        }
        const int extra = cp < 0x800 ? 1 : (cp < 0x10000 ? 2 : 3);
        constexpr unsigned prefix[] = {0, 0xc0, 0xe0, 0xf0};
        result += char(prefix[extra] | (cp >> (6 * extra)));
        for (int i = extra - 1; i >= 0; --i) result += char(0x80 | ((cp >> (6 * i)) & 63));
    }

    std::string string() {
        expect('"');
        std::string result;
        while (!take('"')) {
            char c = peek();
            if (static_cast<unsigned char>(c) < 32) fail("unterminated string or control character");
            ++pos_;
            if (c != '\\') {
                result += c;
                continue;
            }
            char escape = peek();
            if (escape == '\0') fail("unterminated escape");
            ++pos_;
            switch (escape) {
            case '"': case '\\': case '/': result += escape; break;
            case 'b': result += '\b'; break;
            case 'f': result += '\f'; break;
            case 'n': result += '\n'; break;
            case 'r': result += '\r'; break;
            case 't': result += '\t'; break;
            case 'u': unicode(result); break;
            default: fail("invalid escape");
            }
        }
        return result;
    }
};

}  // namespace ref
