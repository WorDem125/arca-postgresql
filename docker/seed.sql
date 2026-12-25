CREATE ROLE keeper LOGIN CREATEDB;
CREATE DATABASE orders;
CREATE DATABASE notes;
CREATE DATABASE isolated;
REVOKE CONNECT ON DATABASE isolated FROM PUBLIC;
REVOKE CONNECT ON DATABASE template1 FROM PUBLIC;
\c orders
CREATE TABLE customers(id int PRIMARY KEY, name text NOT NULL);
CREATE TABLE orders(id int PRIMARY KEY, customer_id int REFERENCES customers, amount int CHECK(amount>0));
INSERT INTO customers VALUES(1,'Анна'),(2,'Иван'),(3,'Олег');
INSERT INTO orders VALUES(1,1,100),(2,2,200),(3,3,300),(4,1,400);
GRANT SELECT ON ALL TABLES IN SCHEMA public TO keeper;
\c notes
CREATE TABLE notes(id int PRIMARY KEY, body text);
INSERT INTO notes VALUES(1,'Контроль ARCA');
GRANT SELECT ON notes TO keeper;
