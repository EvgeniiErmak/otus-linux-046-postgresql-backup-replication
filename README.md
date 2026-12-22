# OTUS — PostgreSQL: Backup + Репликация

Домашнее задание № 046.
Курс «Администратор Linux. Professional».

Автор: [Евгений Ермак](https://github.com/EvgeniiErmak).

## Цель задания

Научиться настраивать репликацию и создавать резервные копии в PostgreSQL.

Необходимо:

- настроить hot_standby репликацию с использованием физических слотов;
- настроить резервное копирование;
- проверить репликацию, целостность данных и восстановление из резервной копии.

## Архитектура

Стенд состоит из четырёх виртуальных машин Ubuntu 24.04 LTS.

| Сервер | IP-адрес | Назначение |
|---|---|---|
| node1 | 192.168.56.141 | PostgreSQL Primary |
| node2 | 192.168.56.142 | Synchronous Hot Standby |
| node3 | 192.168.56.143 | Asynchronous Hot Standby |
| barman | 192.168.56.144 | Резервное копирование и архивирование WAL |

Хостовая ОС — Ubuntu Server 26.04.1 LTS.

Программное обеспечение:

- VirtualBox 7.2.20;
- Vagrant 2.4.9;
- Ansible Core 2.20.1;
- PostgreSQL 16.16;
- Barman 3.10.0.

Каждая виртуальная машина: 4 vCPU, 4096 МБ RAM.

## Структура репозитория

- [Vagrantfile](Vagrantfile) — создание виртуальных машин.
- [Ansible](ansible/) — автоматизация развёртывания.
- [Inventory](ansible/inventory/) — описание серверов.
- [Playbooks](ansible/playbooks/) — установка и настройка.
- [PostgreSQL](configs/postgresql/) — конфигурационные файлы.
- [Barman](configs/barman/) — настройки резервного копирования и восстановления.
- [SQL](sql/) — тестовые данные.
- [Tests](tests/) — автоматизированные проверки.
- [Logs](logs/) — результаты выполнения и тестирования.

## Развёртывание

На хосте с установленными VirtualBox, Vagrant и Ansible:

```bash
git clone https://github.com/EvgeniiErmak/otus-linux-046-postgresql-backup-replication.git
cd otus-linux-046-postgresql-backup-replication

vagrant validate
vagrant up
```

Создание локальных секретов для нового стенда:

```bash
(
    umask 077
    printf 'replication_password: "%s"\n' "$(openssl rand -hex 32)" > ansible/group_vars/secrets.yml
    printf 'barman_password: "%s"\n' "$(openssl rand -hex 32)" > ansible/group_vars/barman-secrets.yml
)
```

Секреты и приватные SSH-ключи не включаются в Git.

Последовательность настройки нового стенда:

```bash
ansible all -m ansible.builtin.ping

for N in 00 01 02 03 04 05 06 07; do
    ansible-playbook ansible/playbooks/"$N"-*.yml || exit 1
done
```

Плейбук 03 создаёт реплики заново, поэтому его нельзя без необходимости повторно запускать на действующем стенде. Плейбук 07 содержит обходной способ устранения проблемы загрузки Barman в VirtualBox.

## Репликация PostgreSQL

Используется физическая потоковая репликация:

- node2: синхронная репликация, слот node2_slot;
- node3: асинхронная репликация, слот node3_slot;
- barman: получение WAL, слот barman_slot.

Для инициализации реплик используется pg_basebackup.

В PostgreSQL 16 файл recovery.conf больше не применяется. Вместо него используются standby.signal и параметры подключения в postgresql.auto.conf, создаваемые pg_basebackup с параметром -R.

[Документация PostgreSQL](https://www.postgresql.org/docs/16/recovery-config.html).

Проверка репликации:

```bash
bash tests/01-test-replication.sh
```

Фактические результаты:

```text
node2:streaming:sync
node3:streaming:async
node2_slot:physical:true
node3_slot:physical:true
ALL REPLICATION TESTS PASSED
```

На всех трёх серверах получено по 10 000 записей.
Контрольная сумма данных совпадает:

```text
55dd7184c7eae5d9a2bae0b66e2924e3
```

[Результаты проверки репликации](logs/test-replication.log).

## Резервное копирование

Barman использует потоковое резервное копирование PostgreSQL и непрерывное получение WAL через физический слот barman_slot.

Проверка и создание резервной копии выполняются на сервере barman от имени системного пользователя barman:

```bash
barman check node1
barman backup node1
barman list-backups node1
```

Проверка созданной резервной копии:

```bash
barman verify-backup node1 20261222T060727
```

Результат фактического выполнения:

```text
Backup ID: 20261222T060727
Status: DONE
Base backup: 23.7 MiB
Size with WALs: 39.7 MiB
backup successfully verified
```

Barman не сохраняет автоматически внешние файлы конфигурации PostgreSQL, расположенные за пределами PGDATA. Для проверочного восстановления используются отдельные конфигурационные файлы из репозитория.

[Документация Barman](https://docs.pgbarman.org/release/3.10.0/).

## Проверка восстановления

[Скрипт тестового восстановления](tests/02-test-barman-restore.sh).

Резервная копия восстановлена в отдельном каталоге на сервере barman.

Восстановленный экземпляр PostgreSQL запущен на порту 55432 с отдельным Unix-сокетом. Проверены количество записей, контрольная сумма и возможность выполнения транзакции записи с последующим ROLLBACK.

Результат:

```text
Expected: 10000:55dd7184c7eae5d9a2bae0b66e2924e3
Restored: 10000:55dd7184c7eae5d9a2bae0b66e2924e3
ALL BARMAN RESTORE TESTS PASSED
```

## Проверка после перезагрузки

После перезагрузки всех четырёх виртуальных машин подтверждены:

| Проверка | Результат |
|---|---|
| Изменение Boot ID всех ВМ | PASS |
| Автоматический запуск PostgreSQL | PASS |
| Автоматический запуск WAL receiver | PASS |
| Восстановление репликации | PASS |
| Активность физических слотов | PASS |
| Сохранность 10 000 записей | PASS |
| Репликация новых записей | PASS |
| Запрет записи на репликах | PASS |
| Архивирование нового WAL | PASS |
| Целостность резервной копии | PASS |
| Повторное восстановление БД | PASS |

[Полный журнал итогового тестирования](logs/restart-test.log).

## Особенности реализации

В ходе тестирования обнаружено зависание ядра Ubuntu на виртуальной машине Barman. Для устранения применены параметры ядра:

```text
nox2apic rcupdate.rcu_normal=1
```

После исправления конфигурации GRUB подтверждена успешная загрузка Barman с указанными параметрами. Итоговое тестирование завершено успешно.

## Итог

Настроены синхронная и асинхронная репликации PostgreSQL с использованием физических слотов, резервное копирование Barman и архивирование WAL.

Работоспособность стенда, сохранность данных и восстановление резервной копии подтверждены практическими тестами 22 декабря 2026 года.
