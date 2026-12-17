# Сборка MPI-версии (часть 2 лабораторной работы).
#
# Примеры:
#   make N=100              # верная версия, itmax=100
#   make N=100 OPT=1        # с таблицами коэффициентов (COEFF_TABLES=1)
#   make N=500 ITMAX=3000   # для проверки сходимости к фиксированной точке
#
# Если mpicc недоступен или сломан, можно собрать системным gcc с библиотекой
# MPI из conda (проверено в WSL):
#   make MPICC=gcc MPIFLAGS="-I$HOME/miniconda3/include -L$HOME/miniconda3/lib -lmpi -lm -Wl,-rpath,$HOME/miniconda3/lib"
#
# Запуск: mpirun -np <P> ./prog   (P <= N)

N      ?= 66
ITMAX  ?= 100
OPT    ?= 0
MPICC  ?= mpicc
CFLAGS ?= -O3 -Wall
MPIFLAGS ?=

# OPT=1 добавляет -DCOEFF_TABLES (макрос включает таблицы коэффициентов).
# Внимание: -DCOEFF_TABLES=0 — НЕ то же самое, что отсутствие макроса;
# main.c в таком случае откажется собираться.
TABLES_FLAG := $(if $(filter 1,$(OPT)),-DCOEFF_TABLES,)

.PHONY: all clean
all: prog

#MPIFLAGS содержит и -I/-L (компиляция), и -lmpi/-lm (ссылка); флаги
#библиотек должны идти ПОСЛЕ исходника, поэтому MPIFLAGS — в самом конце.
prog: main.c
	$(MPICC) $(CFLAGS) -DN=$(N) -DITMAX=$(ITMAX) $(TABLES_FLAG) -o prog main.c $(MPIFLAGS)

clean:
	rm -f prog prog_*