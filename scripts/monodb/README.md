| Script | Description |
|--|--|
| [mysql-health.sh](https://github.com/monobilisim/mono.sh/blob/main/database/mysql-health.sh) | Checks the status of MySQL and MySQL cluster |
| [pgsql-health.sh](https://github.com/monobilisim/mono.sh/blob/main/database/pgsql-health.sh) | Checks the status of PostgreSQL and Patroni cluster |
| [dumpimport.sh](https://github.com/monobilisim/mono.sh/blob/main/scripts/monodb/dumpimport.sh) | MySQL/MariaDB --> MariaDB migration with mydumper/myloader, table by table (dump --> load --> row-count check --> delete dump), so only one table's dump is kept on disk; nothing on the target is dropped |
