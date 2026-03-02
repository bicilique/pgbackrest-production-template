-- =============================================================================
-- init.sql  –  Database & Role Bootstrap
-- Executed automatically by the postgres Docker entrypoint on first start.
-- =============================================================================

-- Create the application database
CREATE DATABASE :"TEST_DEV_DB"
    OWNER :"POSTGRES_USER"
    ENCODING 'UTF8'
    LC_COLLATE 'en_US.UTF-8'
    LC_CTYPE   'en_US.UTF-8'
    TEMPLATE template0;

-- Create the application user
CREATE USER :"TEST_DEV_USER" WITH
    ENCRYPTED PASSWORD :'TEST_DEV_PASSWORD'
    NOSUPERUSER
    NOCREATEDB
    NOCREATEROLE
    LOGIN;

-- Grant connect privilege
GRANT CONNECT ON DATABASE :"TEST_DEV_DB" TO :"TEST_DEV_USER";

-- Create the replication user
CREATE USER :"POSTGRES_REPLICATION_USER" WITH
    ENCRYPTED PASSWORD :'POSTGRES_REPLICATION_PASSWORD'
    REPLICATION
    LOGIN;

\connect :"TEST_DEV_DB"

-- Grant schema usage to app user
GRANT USAGE ON SCHEMA public TO :"TEST_DEV_USER";
GRANT CREATE ON SCHEMA public TO :"TEST_DEV_USER";
ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO :"TEST_DEV_USER";
ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT USAGE, SELECT ON SEQUENCES TO :"TEST_DEV_USER";
