#!/bin/bash

# URL страницы со списком IP-адресов TasiX
TASIX_URL="https://tasix.sarkor.uz/full"

# Зона FreePBX Firewall, куда будут добавлены IP-адреса
# Обычно для доверенных IP используется "Trusted"
FIREWALL_ZONE="trusted"

# Временный файл для скачивания страницы
TEMP_HTML_FILE="/tmp/tasix_full.html"

# Временный файл для хранения извлеченных IP-адресов
TEMP_IP_LIST="/tmp/tasix_ip_list.txt"

# Файл для хранения последних успешно добавленных IP-адресов
# Это необходимо для идемпотентности: знать, что удалять при следующем запуске
LAST_ADDED_IPS_FILE="/var/lib/freepbx/tasix_last_added_ips.txt"

# --- Функция для логирования ---
log_message() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') - $1" | tee -a /var/log/tasix_firewall_update.log
}

# --- Проверка наличия необходимых утилит ---
check_deps() {
    for cmd in curl grep sed cut fwconsole; do
        if ! command -v "$cmd" &> /dev/null; then
            log_message "Ошибка: Команда '$cmd' не найдена. Пожалуйста, установите ее или убедитесь, что fwconsole доступен в PATH."
            exit 1
        fi
    done
}

# --- Загрузка страницы и извлечение IP-адресов ---
get_tasix_ips() {
    log_message "Загрузка списка IP-адресов TasiX с $TASIX_URL..."
    if ! curl -s "$TASIX_URL" > "$TEMP_HTML_FILE"; then
        log_message "Ошибка: Не удалось загрузить страницу $TASIX_URL."
        return 1
    fi

    log_message "Извлечение IP-адресов из загруженной страницы..."
    # Используем более точное регулярное выражение для IP-адресов (с поддержкой CIDR)
    # и фильтруем пустые строки, а также убираем лишние пробелы.
    grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?\b' "$TEMP_HTML_FILE" | sed '/^$/d' | sort -u > "$TEMP_IP_LIST"

    if [ ! -s "$TEMP_IP_LIST" ]; then
        log_message "Предупреждение: Не удалось извлечь IP-адреса из страницы. Возможно, изменилась структура страницы или страница пуста."
        return 1
    fi
    log_message "Извлечено $(wc -l < "$TEMP_IP_LIST") уникальных IP-адресов."
    return 0
}

# --- Обновление списка IP-адресов в FreePBX Firewall ---
update_freepbx_firewall() {
    log_message "Начало обновления IP-адресов в зоне FreePBX Firewall: $FIREWALL_ZONE..."

    # Получаем текущий список IP-адресов в указанной зоне Firewall.
    # Используем "-n" для чистого вывода только значений, затем grep для IP-адресов.
    current_ips=$(sudo fwconsole firewall list zone "$FIREWALL_ZONE" -n 2>/dev/null | grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?\b' | sort -u)
    # Добавляем проверку, если fwconsole list zone завершилась с ошибкой (например, Firewall выключен)
    if [ $? -ne 0 ]; then
        log_message "Предупреждение: Не удалось получить текущий список IP из зоны $FIREWALL_ZONE. Возможно, Firewall выключен или возникла другая ошибка. Скрипт попытается продолжить."
        current_ips="" # Очищаем список, чтобы не пытаться удалять несуществующие IP
    fi

    # Читаем список IP-адресов, которые мы добавляли в прошлый раз
    previous_tasix_ips=""
    if [ -f "$LAST_ADDED_IPS_FILE" ]; then
        previous_tasix_ips=$(cat "$LAST_ADDED_IPS_FILE")
    fi

    # Сначала удаляем все IP-адреса, которые были добавлены скриптом ранее
    log_message "Удаление старых TasiX IP-адресов из зоны $FIREWALL_ZONE..."
    for ip in $previous_tasix_ips; do
        # Проверяем, существует ли IP в текущем списке зоны, прежде чем пытаться его удалить
        if echo "$current_ips" | grep -qE "^$ip$"; then
            log_message "Попытка удаления: $ip"
            # Используем del [zone] [id]
            sudo fwconsole firewall del "$FIREWALL_ZONE" "$ip"
            # Добавляем небольшой таймаут, чтобы не перегружать fwconsole
            sleep 0.05
        else
            log_message "IP $ip не найден в текущем списке зоны ($FIREWALL_ZONE), пропуск удаления."
        fi
    done
    log_message "Завершено удаление старых TasiX IP-адресов."

    # Добавляем новые IP-адреса из TEMP_IP_LIST в зону Firewall
    log_message "Добавление новых IP-адресов в зону $FIREWALL_ZONE..."
    newly_added_ips=""
    while IFS= read -r ip; do
        # Проверяем, чтобы не добавить уже существующий IP (хотя мы уже удалили старые, эта проверка дополнительная)
        if ! echo "$current_ips" | grep -qE "^$ip$"; then
            log_message "Попытка добавления: $ip"
            # Используем add [zone] [id]
            sudo fwconsole firewall add "$FIREWALL_ZONE" "$ip"
            # Добавляем IP в список, только если команда добавления была успешной
            if [ $? -eq 0 ]; then
                newly_added_ips+=" $ip"
            else
                log_message "Ошибка при добавлении IP: $ip. Проверьте вывод fwconsole. Возможно, этот IP уже существует или невалиден."
            fi
            # Добавляем небольшой таймаут
            sleep 0.05
        else
            log_message "IP $ip уже существует в зоне $FIREWALL_ZONE (или был удален, но остался в текущем списке до перезагрузки), пропуск добавления."
        fi
    done < "$TEMP_IP_LIST"

    # Сохраняем список только что добавленных IP-адресов
    echo "$newly_added_ips" | xargs > "$LAST_ADDED_IPS_FILE" # xargs удалит лишние пробелы

    log_message "Обновление зоны $FIREWALL_ZONE завершено."
    return 0
}

# --- Применение правил Firewall ---
apply_firewall_rules() {
    log_message "Применение правил FreePBX Firewall..."
    # Проверяем, включен ли файрвол, и если нет, включаем его перед рестартом
    if ! sudo fwconsole firewall isenabled; then
        log_message "FreePBX Firewall не активен. Включение..."
        sudo fwconsole firewall enable
        if [ $? -ne 0 ]; then
            log_message "Ошибка: Не удалось включить FreePBX Firewall."
            return 1
        fi
    fi

    sudo fwconsole firewall restart
    if [ $? -eq 0 ]; then
        log_message "Правила FreePBX Firewall успешно применены/перезапущены."
    else
        log_message "Ошибка: Не удалось применить/перезапустить правила FreePBX Firewall. Проверьте логи FreePBX."
        return 1
    fi
    return 0
}

# --- Основная логика скрипта ---
main() {
    log_message "--- Запуск скрипта обновления IP-адресов TasiX для FreePBX Firewall ---"
    check_deps

    get_tasix_ips
    if [ $? -ne 0 ]; then
        log_message "Завершение из-за ошибки при получении IP-адресов."
        cleanup
        exit 1
    fi

    update_freepbx_firewall
    if [ $? -ne 0 ]; then
        log_message "Завершение из-за ошибки при обновлении FreePBX Firewall."
        cleanup
        exit 1
    fi

    apply_firewall_rules
    if [ $? -ne 0 ]; then
        log_message "Завершение из-за ошибки при применении правил Firewall."
        cleanup
        exit 1
    fi

    log_message "--- Скрипт обновления IP-адресов TasiX завершен успешно ---"
    cleanup
}

# --- Очистка временных файлов ---
cleanup() {
    log_message "Очистка временных файлов..."
    rm -f "$TEMP_HTML_FILE" "$TEMP_IP_LIST"
}

# Вызов основной функции
main

exit 0

