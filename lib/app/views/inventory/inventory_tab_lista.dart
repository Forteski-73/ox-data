import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:excel/excel.dart' as excel;
import 'package:provider/provider.dart';
import 'package:intl/intl.dart';
import 'package:oxdata/app/core/models/inventory_model.dart';
import 'package:oxdata/app/core/services/inventory_service.dart';
import 'package:oxdata/app/views/inventory/inventory_adm_records_page.dart';
import 'package:oxdata/app/core/services/message_service.dart';
import 'package:oxdata/app/core/utils/download_file.dart';
import 'package:oxdata/app/views/inventory/down_inventory_dialog.dart';
import 'package:flutter_spinkit/flutter_spinkit.dart';

/// Largura máxima do conteúdo da aba no desktop (grid, busca e totalizadores).
const double _kMaxContentWidth = 1920;

/// Modos de filtro para colunas de data (Último download, Finalizado em...).
enum DateFilterMode {
  todos,
  semData,
  comData,
  apos,
  antes,
  periodo,
}

/// Estado imutável de um filtro de coluna de data.
class DateColumnFilter {
  final DateFilterMode mode;
  final DateTime? date;        // usado em "apos" / "antes"
  final DateTimeRange? range;  // usado em "periodo"

  const DateColumnFilter({
    this.mode = DateFilterMode.todos,
    this.date,
    this.range,
  });

  static const none = DateColumnFilter();

  bool get isActive => mode != DateFilterMode.todos;

  static DateTime _dayOnly(DateTime d) => DateTime(d.year, d.month, d.day);

  /// Compara apenas a data (sem hora) do valor com o filtro.
  bool matches(DateTime? value) {
    final day = value == null ? null : _dayOnly(value.toLocal());

    switch (mode) {
      case DateFilterMode.todos:
        return true;
      case DateFilterMode.semData:
        return day == null;
      case DateFilterMode.comData:
        return day != null;
      case DateFilterMode.apos:
        // Estritamente depois do dia escolhido (ex.: > 27/11 => a partir de 28/11)
        return day != null && date != null && day.isAfter(_dayOnly(date!));
      case DateFilterMode.antes:
        // Estritamente antes do dia escolhido
        return day != null && date != null && day.isBefore(_dayOnly(date!));
      case DateFilterMode.periodo:
        // Período inclusivo nas duas pontas
        return day != null &&
            range != null &&
            !day.isBefore(_dayOnly(range!.start)) &&
            !day.isAfter(_dayOnly(range!.end));
    }
  }

  String label({required String emptyLabel, required String filledLabel}) {
    final fmt = DateFormat('dd/MM/yyyy');
    switch (mode) {
      case DateFilterMode.todos:
        return 'Todos';
      case DateFilterMode.semData:
        return emptyLabel;
      case DateFilterMode.comData:
        return filledLabel;
      case DateFilterMode.apos:
        return 'Após ${fmt.format(date!)}';
      case DateFilterMode.antes:
        return 'Antes de ${fmt.format(date!)}';
      case DateFilterMode.periodo:
        return '${fmt.format(range!.start)} a ${fmt.format(range!.end)}';
    }
  }
}

/// Aba "Lista de Inventários" da InventoryAdmPage.
///
/// Contém toda a lógica que antes vivia direto na InventoryAdmPage:
/// busca dos dados, filtros, KPIs, tabela (desktop) / cards (mobile),
/// download de TXT, exportação da seleção para Excel e exclusão de inventário.
///
/// Ao selecionar um inventário, a tela de registros é exibida embutida
/// na própria aba (sem navegação de rota), com um botão de voltar
/// que retorna para a lista.
class InventoryTabLista extends StatefulWidget {
  const InventoryTabLista({super.key});

  @override
  State<InventoryTabLista> createState() => _InventoryTabListaState();
}

class _InventoryTabListaState extends State<InventoryTabLista> {
  bool _isLoading = true;
  List<InventoryModel> _allInventories = [];

  // Controla qual "tela" está visível dentro da aba: lista ou detalhe.
  InventoryModel? _selectedInventory;

  // Inventários marcados no grid (desktop) para exportação — por inventCode.
  final Set<String> _checkedCodes = {};

  final TextEditingController _searchController = TextEditingController();
  String          _searchQuery = "";
  String?         _selectedStatus;
  DateTimeRange?  _selectedDateRange;

  // Filtros das colunas de data
  DateColumnFilter _lastDownloadFilter = DateColumnFilter.none;
  DateColumnFilter _finishedFilter     = DateColumnFilter.none;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _fetchInventories();
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _fetchInventories() async {
    if (!mounted) return;
    setState(() => _isLoading = true);

    try {
      final inventoryService = context.read<InventoryService>();
      await inventoryService.fetchAllInventoriesFromApiOnly();

      if (mounted) {
        setState(() {
          _allInventories = inventoryService.inventories;
          final codes = _allInventories.map((i) => i.inventCode).toSet();
          _checkedCodes.retainWhere(codes.contains);
          _isLoading = false;
        });
      }
    } catch (e) {
      debugPrint("Erro ao buscar inventários: $e");
      if (mounted) {
        setState(() => _isLoading = false);
        MessageService.showError("Erro ao carregar a lista de inventários.");
      }
    }
  }

  Future<void> _downloadInventoryTxt(InventoryModel inventory) async {
    try {
      final selectedColumns = await showDialog<List<String>>(
        context: context,
        builder: (_) => DownloadInventoryDialog(
          inventoryCode: inventory.inventCode ?? '',
        ),
      );

      if (selectedColumns == null || selectedColumns.isEmpty) {
        MessageService.showError("Selecione pelo menos uma coluna.");
        return;
      }

      final records = await context
          .read<InventoryService>()
          .getRecordsListByInventCode(inventory.inventCode ?? '');

      if (records.isEmpty) {
        MessageService.showError("Nenhum registro encontrado.");
        return;
      }

      final buffer = StringBuffer();

      for (final r in records) {
        // Devolve o Map de forma limpa sem serializar devarde
        final Map<String, dynamic> jsonMap = r.toMap();

        final line = selectedColumns.map((col) {
          final value = jsonMap[col];
          if (value == null) return "";

          String strValue = value.toString();

          // Remove o zero à esquerda apenas na penúltima coluna
          final colIndex = selectedColumns.indexOf(col);
          if (colIndex == selectedColumns.length - 2) {
            strValue = strValue.replaceFirst(RegExp(r'^0+'), '');
          }

          return strValue;
        }).join(";");

        buffer.write(line);
        buffer.write('\r\n');
      }

      final txtContent = buffer.toString();

      await DownloadFile.saveTxt(
        txtContent,
        "${inventory.inventCode}.txt",
      );

      MessageService.showSuccess(
        "Download do inventário ${inventory.inventCode} concluído!",
      );

      await _registerLastDownload(inventory.inventCode);
    } catch (e) {
      MessageService.showError("Falha ao gerar arquivo de download.");
    }
  }

  /// Envia à API a data do download e atualiza a coluna "Baixado em".
  /// Uma falha aqui não invalida o download, apenas avisa o usuário.
  Future<void> _registerLastDownload(String inventCode) async {
    if (!mounted) return;
    final date = await context
        .read<InventoryService>()
        .registerLastDownload(inventCode);

    if (!mounted) return;

    if (date == null) {
      MessageService.showWarning(
        "Arquivo baixado, mas não foi possível registrar a data do download.",
      );
      return;
    }

    setState(() {
      _allInventories = _allInventories
          .map((i) => i.inventCode == inventCode
              ? i.copyWith(inventLastDownload: date)
              : i)
          .toList();
    });
  }

  Future<void> _confirmDelete(InventoryModel inventory) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text("Confirmar Exclusão"),
        content: Text("Deseja realmente excluir o inventário '${inventory.inventName}'? Esta ação não pode ser desfeita."),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text("Cancelar")),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            child: const Text("Excluir"),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      try {
        final inventoryService = context.read<InventoryService>();

        await inventoryService.deleteAllRecordsByInventCode(inventory.inventCode);
        await inventoryService.refreshSelectedInventoryState(inventory.inventCode);

        if (mounted) {
          await _fetchInventories(); // Atualiza a lista da página
          MessageService.showSuccess("Inventário '${inventory.inventName}' excluído com sucesso!");
        }
      } catch (e) {
        debugPrint("Erro ao excluir inventário: $e");
        if (mounted) {
          MessageService.showError("Erro ao excluir o inventário.");
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // Se houver um inventário selecionado, mostra a tela de detalhe
    // embutida na própria aba, em vez de navegar para uma nova rota.
    if (_selectedInventory != null) {
      return _buildRecordsView(_selectedInventory!);
    }

    final filteredInventories = _allInventories.where((item) {
      final searchLower = _searchQuery.toLowerCase();
      final name = item.inventName?.toLowerCase() ?? "";
      final code = item.inventCode?.toLowerCase() ?? "";
      final sector = item.inventSector?.toLowerCase() ?? "";
      final user = item.inventUser?.toLowerCase() ?? "";

      final bool isFinalizado = item.inventStatus.toString().toLowerCase().contains('finalizado');
      final String statusText = isFinalizado ? "Concluído" : "Em andamento";

      final matchesSearch = name.contains(searchLower) || code.contains(searchLower) || sector.contains(searchLower) || user.contains(searchLower);
      final matchesStatus = _selectedStatus == null || statusText == _selectedStatus;
      final matchesDate = _selectedDateRange == null || (item.inventCreated != null &&
          item.inventCreated!.isAfter(_selectedDateRange!.start.subtract(const Duration(days: 1))) &&
          item.inventCreated!.isBefore(_selectedDateRange!.end.add(const Duration(days: 1))));

      final matchesLastDownload = _lastDownloadFilter.matches(item.inventLastDownload);
      final matchesFinished     = _finishedFilter.matches(item.inventFinished);

      return matchesSearch && matchesStatus && matchesDate && matchesLastDownload && matchesFinished;
    }).toList();

    final int totalFiles = filteredInventories.length;
    final double totalItemsCounted = filteredInventories.fold(0.0, (sum, item) => sum + (item.inventTotal ?? 0));
    final bool isDesktop = MediaQuery.of(context).size.width >= 900;

    return Column(
      children: [
        _buildSearchField(isDesktop),
        _buildTotalizersCards(totalFiles, totalItemsCounted, isDesktop),
        if (isDesktop && _checkedCodes.isNotEmpty)
          _buildSelectionBar(filteredInventories),
        Expanded(
          child: _isLoading
              ? const Center(child: SpinKitThreeBounce(color: Colors.white, size: 30.0))
              : RefreshIndicator(
                  onRefresh: _fetchInventories,
                  color: Colors.indigo,
                  child: filteredInventories.isEmpty
                      ? _buildEmptyState()
                      : Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: _kMaxContentWidth),
                            child: isDesktop
                                ? _buildWebGridTable(filteredInventories)
                                : _buildMobileCardsList(filteredInventories),
                          ),
                        ),
                ),
        ),
      ],
    );
  }

  /// Renderiza a "tela" de detalhe do inventário embutida na própria aba,
  /// com uma barra superior própria contendo o botão de voltar.
  Widget _buildRecordsView(InventoryModel inventory) {
    return Column(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
          color: Colors.white,
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back_rounded, color: Colors.indigo),
                tooltip: 'Voltar para a lista',
                onPressed: () => setState(() => _selectedInventory = null),
              ),
              Expanded(
                child: Text(
                  inventory.inventName ?? inventory.inventCode ?? '',
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 16,
                    color: Color(0xFF0F172A),
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: InventoryAdmRecordsPage(
            inventory: inventory,
          ),
        ),
      ],
    );
  }

  Widget _buildSearchField(bool isDesktop) {
    return Container(
      padding: EdgeInsets.symmetric(horizontal: isDesktop ? 16.0 : 10.0, vertical: 10.0),
      decoration: const BoxDecoration(
        color: Colors.white,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _kMaxContentWidth),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: TextField(
                    controller: _searchController,
                    onChanged: (value) => setState(() => _searchQuery = value),
                    decoration: InputDecoration(
                      hintText: 'Filtrar inventários..',
                      hintStyle: TextStyle(
                        color: Colors.blueGrey[300],
                        fontSize: 15,
                        fontWeight: FontWeight.w400,
                      ),
                      prefixIcon: const Icon(
                        Icons.search_rounded,
                        color: Colors.indigo,
                        size: 22,
                      ),
                      suffixIcon: _searchController.text.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.close_rounded, size: 20),
                              style: IconButton.styleFrom(
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(8),
                                ),
                              ),
                              onPressed: () {
                                _searchController.clear();
                                setState(() => _searchQuery = '');
                              },
                            )
                          : null,
                      filled: true,
                      fillColor: const Color(0xFFF8FAFC),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 14,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide: BorderSide.none,
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide: const BorderSide(
                          color: Color(0xFFE2E8F0),
                          width: 1,
                        ),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(4),
                        borderSide: const BorderSide(
                          color: Colors.indigo,
                          width: 1,
                        ),
                      ),
                    ),
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  icon: Icon(Icons.filter_list_rounded, color: _selectedStatus != null ? Colors.indigo : Colors.grey),
                  style: IconButton.styleFrom(
                    minimumSize: const Size(50, double.infinity),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                      side: const BorderSide(color: Color(0xFFE2E8F0), width: 1),
                    ),
                  ),
                  onPressed: () async {
                    final String? result = await showModalBottomSheet<String>(
                      context: context,
                      builder: (ctx) => Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ListTile(title: const Text("Todos"), onTap: () => Navigator.pop(ctx, null)),
                          ListTile(title: const Text("Concluído"), onTap: () => Navigator.pop(ctx, "Concluído")),
                          ListTile(title: const Text("Em andamento"), onTap: () => Navigator.pop(ctx, "Em andamento")),
                        ],
                      ),
                    );
                    setState(() => _selectedStatus = result);
                  },
                ),
                const SizedBox(width: 4),
                IconButton(
                  icon: Icon(Icons.calendar_today_rounded, color: _selectedDateRange != null ? Colors.indigo : Colors.grey),
                  style: IconButton.styleFrom(
                    minimumSize: const Size(50, double.infinity),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                      side: const BorderSide(color: Color(0xFFE2E8F0), width: 1),
                    ),
                  ),
                  onPressed: () async {
                    final range = await showDateRangePicker(
                      context: context,
                      firstDate: DateTime(2023),
                      lastDate: DateTime.now(),
                      initialDateRange: _selectedDateRange,
                    );
                    if (range != null) setState(() => _selectedDateRange = range);
                  },
                ),
                const SizedBox(width: 4),
                _buildDateFilterButton(
                  icon: Icons.event_available_rounded,
                  filter: _finishedFilter,
                  tooltip: 'Finalizado em: ${_finishedLabel()}',
                  onPressed: _openFinishedFilter,
                ),
                const SizedBox(width: 4),
                _buildDateFilterButton(
                  icon: Icons.download_done_rounded,
                  filter: _lastDownloadFilter,
                  tooltip: 'Último download: ${_lastDownloadLabel()}',
                  onPressed: _openLastDownloadFilter,
                ),
                const SizedBox(width: 4),
                IconButton(
                  icon: Icon(Icons.filter_alt_off_rounded, color: (_selectedStatus != null || _selectedDateRange != null || _lastDownloadFilter.isActive || _finishedFilter.isActive) ? Colors.indigo : Colors.grey),
                  style: IconButton.styleFrom(
                    minimumSize: const Size(50, double.infinity),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                      side: const BorderSide(color: Color(0xFFE2E8F0), width: 1),
                    ),
                  ),
                  onPressed: () => setState(() {
                    _selectedStatus = null;
                    _selectedDateRange = null;
                    _lastDownloadFilter = DateColumnFilter.none;
                    _finishedFilter = DateColumnFilter.none;
                  }),
                ),
                const SizedBox(width: 4),
                IconButton(
                  icon: const Icon(Icons.refresh_rounded, color: Colors.indigo),
                  style: IconButton.styleFrom (
                    minimumSize: const Size(50, double.infinity),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                      side: const BorderSide(color: Color(0xFFE2E8F0), width: 1),
                    ),
                  ),
                  tooltip: 'Atualizar Lista',
                  onPressed: _isLoading ? null : () => _fetchInventories(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTotalizersCards(int files, double items, bool isDesktop) {
    final cards = [
      _buildKPIItem("Contagens", files.toDouble(), Icons.folder_open_rounded, Colors.indigo,),
      _buildKPIItem("Total Itens", items.toDouble(), Icons.playlist_add_check_rounded, Colors.teal, 2,),
    ];

    return Container(
      padding: const EdgeInsets.fromLTRB(6, 8, 6, 0),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _kMaxContentWidth),
          child: isDesktop
              ? Row(
                  children: [
                    Expanded(child: cards[0]),
                    const SizedBox(width: 16),
                    Expanded(child: cards[1]),
                  ],
                )
              : Row(
                  children: [
                    Expanded(child: cards[0]),
                    const SizedBox(width: 8),
                    Expanded(child: cards[1]),
                  ],
                ),
        ),
      ),
    );
  }

  Widget _buildKPIItem(String title, double? value, IconData icon, Color color, [int decimalDigits = 0,]) {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFF1F5F9)),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
                color: color.withOpacity(0.1),
                borderRadius: BorderRadius.circular(10)),
            child: Icon(icon, color: color, size: 26),
          ),
          const SizedBox(width: 16),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 14,
                  color: Colors.grey.shade700,
                  fontWeight: FontWeight.w500,
                ),
              ),
              Text(
                NumberFormat.decimalPattern('pt_BR')
                    .format((value ?? 0.0).round()),
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: Color(0xFF0F172A),
                ),
              ),
            ],
          )
        ],
      ),
    );
  }

  Widget _buildWebGridTable(List<InventoryModel> list) {
    return Container(
      margin: const EdgeInsets.only(top: 8, bottom: 4),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 12,
            ),
            color: const Color(0xFFF1F5F9),
            child: Row(
              children: [
                SizedBox(
                  width: 40,
                  child: Checkbox(
                    tristate: true,
                    value: _allChecked(list)
                        ? true
                        : (_someChecked(list) ? null : false),
                    activeColor: Colors.indigo,
                    onChanged: (_) => _toggleCheckAll(list),
                  ),
                ),
                Expanded(
                  flex: 1,
                  child: Text(
                    "USUÁRIO",
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF475569),
                    ),
                  ),
                ),
                Expanded(
                  flex: 3,
                  child: Text(
                    "CÓDIGO",
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF475569),
                    ),
                  ),
                ),
                Expanded(
                  flex: 3,
                  child: Text(
                    "NOME",
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF475569),
                    ),
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: Text(
                    "SETOR",
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF475569),
                    ),
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: Text(
                    "QUANTIDADE",
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF475569),
                    ),
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: _buildFilterableHeader(
                    text: "FINALIZADO EM",
                    filter: _finishedFilter,
                    tooltip: 'Filtrar: ${_finishedLabel()}',
                    onTap: _openFinishedFilter,
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: _buildFilterableHeader(
                    text: "BAIXADO EM",
                    filter: _lastDownloadFilter,
                    tooltip: 'Filtrar: ${_lastDownloadLabel()}',
                    onTap: _openLastDownloadFilter,
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: Text(
                    "SITUAÇÃO",
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF475569),
                    ),
                  ),
                ),
                SizedBox(
                  width: 140,
                  child: Text(
                    "AÇÕES",
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF475569),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            // Fonte um pouco menor nas linhas do grid
            child: DefaultTextStyle.merge(
              style: const TextStyle(fontSize: 13),
              child: ListView.separated(
              itemCount: list.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final item = list[index];

                final isFinalizado = item.inventStatus
                    .toString()
                    .toLowerCase()
                    .contains('finalizado');

                final statusColor =
                    isFinalizado ? Colors.green : Colors.orange;

                final isChecked = _checkedCodes.contains(item.inventCode);

                return Container(
                  color: isChecked ? Colors.indigo.withOpacity(0.05) : null,
                  child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 0,),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 40,
                        child: Checkbox(
                          value: isChecked,
                          activeColor: Colors.indigo,
                          onChanged: (value) => _toggleCheckOne(item, value),
                        ),
                      ),
                      Expanded(
                        flex: 1,
                        child: Text(
                          item.inventUser ?? '',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Expanded(
                        flex: 3,
                        child: Text(
                          item.inventCode ?? '',
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                            color: Colors.indigo,
                          ),
                        ),
                      ),
                      Expanded(
                        flex: 3,
                        child: Text(
                          item.inventName ?? '',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          item.inventSector ?? '',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          NumberFormat.decimalPatternDigits(locale: 'pt_BR', decimalDigits: 2).format(item.inventTotal ?? 0.0),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          _formatDateTime(item.inventFinished),
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: item.inventFinished == null
                                ? Colors.grey
                                : null,
                          ),
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          _formatDateTime(item.inventLastDownload),
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: item.inventLastDownload == null
                                ? Colors.grey
                                : null,
                          ),
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: statusColor.withOpacity(0.12),
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: Text(
                              isFinalizado
                                  ? "CONCLUÍDO"
                                  : "EM ANDAMENTO",
                              style: TextStyle(
                                color: statusColor.shade700,
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 140,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              iconSize: 18,
                              icon: const Icon(Icons.file_download_rounded,),
                              style: IconButton.styleFrom(
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(8),
                                ),
                              ),
                              tooltip: 'Baixar TXT',
                              onPressed: isFinalizado
                                  ? () => _downloadInventoryTxt(item)
                                  : null,
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              iconSize: 18,
                              icon: const Icon(
                                Icons.delete_outline_rounded,
                                color: Colors.red,
                              ),
                              style: IconButton.styleFrom(
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(8),
                                ),
                              ),
                              tooltip: 'Excluir',
                              onPressed: () => _confirmDelete(item),
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              iconSize: 18,
                              icon: const Icon(
                                Icons.arrow_forward_rounded,
                                color: Colors.indigo,
                              ),
                              style: IconButton.styleFrom(
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(8),
                                ),
                              ),
                              tooltip: 'Abrir',
                              onPressed: () => _selectInventoryRow(item),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  ),
                );
              },
            ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMobileCardsList(List<InventoryModel> list) {
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 0),
      itemCount: list.length,
      itemBuilder: (context, index) {
        final item = list[index];

        final isFinalizado =
            item.inventStatus.toString().toLowerCase().contains('finalizado');

        final statusColor = isFinalizado ? Colors.green : Colors.orange;

        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => _selectInventoryRow(item),
            child: Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(0.04),
                    blurRadius: 8,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: IntrinsicHeight(
                child: Row(
                  children: [
                    Container(
                      width: 6,
                      decoration: BoxDecoration(
                        color: statusColor,
                        borderRadius: const BorderRadius.only(
                          topLeft: Radius.circular(12),
                          bottomLeft: Radius.circular(12),
                        ),
                      ),
                    ),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    item.inventCode ?? '',
                                    style: const TextStyle(
                                      color: Colors.indigo,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 14,
                                    ),
                                  ),
                                ),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: statusColor.withOpacity(0.12),
                                    borderRadius: BorderRadius.circular(20),
                                  ),
                                  child: Text(
                                    isFinalizado ? 'CONCLUÍDO' : 'EM ANDAMENTO',
                                    style: TextStyle(
                                      color: statusColor,
                                      fontSize: 14,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              item.inventName ?? '',
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFF2D3142),
                              ),
                            ),
                            const SizedBox(height: 2),
                            Wrap(
                              spacing: 12,
                              runSpacing: 2,
                              children: [
                                _buildCardDateInfo(
                                  Icons.event_available_rounded,
                                  'Finalizado em',
                                  item.inventFinished,
                                ),
                                _buildCardDateInfo(
                                  Icons.download_done_rounded,
                                  'Último download',
                                  item.inventLastDownload,
                                ),
                              ],
                            ),
                            Row(
                              children: [
                                const Icon(
                                  Icons.factory_rounded,
                                  size: 16,
                                  color: Colors.grey,
                                ),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: Text(
                                    item.inventSector ?? 'Geral',
                                    style: const TextStyle(fontSize: 12),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                      minWidth: 32, minHeight: 32),
                                  icon: const Icon(Icons.file_download_rounded, size: 22),
                                  style: IconButton.styleFrom(
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                  ),
                                  onPressed: isFinalizado
                                      ? () => _downloadInventoryTxt(item)
                                      : null,
                                ),
                                IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                      minWidth: 32, minHeight: 32),
                                  icon: const Icon(Icons.delete_outline_rounded,
                                      color: Colors.red, size: 22),
                                  style: IconButton.styleFrom(
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                  ),
                                  onPressed: () => _confirmDelete(item),
                                ),
                                IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                      minWidth: 32, minHeight: 32),
                                  icon: const Icon(Icons.arrow_forward_rounded,
                                      color: Colors.indigo, size: 22),
                                  style: IconButton.styleFrom(
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                  ),
                                  onPressed: () => _selectInventoryRow(item),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  // ----------------------------------------------------------------------
  // FILTROS DE COLUNAS DE DATA
  // ----------------------------------------------------------------------

  String _lastDownloadLabel() => _lastDownloadFilter.label(
        emptyLabel: 'Sem download',
        filledLabel: 'Com download',
      );

  String _finishedLabel() => _finishedFilter.label(
        emptyLabel: 'Não finalizado',
        filledLabel: 'Finalizado',
      );

  Future<void> _openLastDownloadFilter() async {
    final result = await _pickDateFilter(
      title: 'Filtrar por último download',
      current: _lastDownloadFilter,
      emptyLabel: 'Sem download',
      emptyIcon: Icons.cloud_off_rounded,
      filledLabel: 'Com download',
      filledIcon: Icons.download_done_rounded,
    );
    if (result != null && mounted) setState(() => _lastDownloadFilter = result);
  }

  Future<void> _openFinishedFilter() async {
    final result = await _pickDateFilter(
      title: 'Filtrar por data de finalização',
      current: _finishedFilter,
      emptyLabel: 'Não finalizado',
      emptyIcon: Icons.hourglass_empty_rounded,
      filledLabel: 'Finalizado',
      filledIcon: Icons.event_available_rounded,
    );
    if (result != null && mounted) setState(() => _finishedFilter = result);
  }

  /// Abre o seletor de filtro de data e devolve o novo filtro,
  /// ou `null` se o usuário cancelar.
  Future<DateColumnFilter?> _pickDateFilter({
    required String title,
    required DateColumnFilter current,
    required String emptyLabel,
    required IconData emptyIcon,
    required String filledLabel,
    required IconData filledIcon,
  }) async {
    Widget option(BuildContext ctx, DateFilterMode mode, String label, IconData icon) {
      final selected = current.mode == mode;
      return ListTile(
        leading: Icon(icon, color: selected ? Colors.indigo : Colors.grey),
        title: Text(
          label,
          style: TextStyle(
            fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
            color: selected ? Colors.indigo : null,
          ),
        ),
        trailing: selected ? const Icon(Icons.check_rounded, color: Colors.indigo) : null,
        onTap: () => Navigator.pop(ctx, mode),
      );
    }

    final mode = await showModalBottomSheet<DateFilterMode>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  title,
                  style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
                ),
              ),
            ),
            option(ctx, DateFilterMode.todos,   'Todos',                 Icons.all_inclusive_rounded),
            option(ctx, DateFilterMode.semData, emptyLabel,              emptyIcon),
            option(ctx, DateFilterMode.comData, filledLabel,             filledIcon),
            option(ctx, DateFilterMode.apos,    'Após uma data (>)',     Icons.keyboard_double_arrow_right_rounded),
            option(ctx, DateFilterMode.antes,   'Antes de uma data (<)', Icons.keyboard_double_arrow_left_rounded),
            option(ctx, DateFilterMode.periodo, 'Período',               Icons.date_range_rounded),
          ],
        ),
      ),
    );

    if (mode == null || !mounted) return null;

    final now = DateTime.now();

    switch (mode) {
      case DateFilterMode.apos:
      case DateFilterMode.antes:
        final date = await showDatePicker(
          context: context,
          firstDate: DateTime(2023),
          lastDate: DateTime(now.year + 1, 12, 31),
          initialDate: current.date ?? now,
          helpText: mode == DateFilterMode.apos ? 'APÓS a data' : 'ANTES da data',
        );
        if (date == null) return null;
        return DateColumnFilter(mode: mode, date: date);

      case DateFilterMode.periodo:
        final range = await showDateRangePicker(
          context: context,
          firstDate: DateTime(2023),
          lastDate: DateTime(now.year + 1, 12, 31),
          initialDateRange: current.range,
          helpText: title,
        );
        if (range == null) return null;
        return DateColumnFilter(mode: mode, range: range);

      default:
        return DateColumnFilter(mode: mode);
    }
  }

  Widget _buildDateFilterButton({
    required IconData icon,
    required DateColumnFilter filter,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    return IconButton(
      icon: Icon(icon, color: filter.isActive ? Colors.indigo : Colors.grey),
      style: IconButton.styleFrom(
        minimumSize: const Size(50, double.infinity),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: const BorderSide(color: Color(0xFFE2E8F0), width: 1),
        ),
      ),
      tooltip: tooltip,
      onPressed: onPressed,
    );
  }

  Widget _buildFilterableHeader({
    required String text,
    required DateColumnFilter filter,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    final color = filter.isActive ? Colors.indigo : const Color(0xFF475569);
    return InkWell(
      borderRadius: BorderRadius.circular(4),
      onTap: onTap,
      child: Tooltip(
        message: tooltip,
        child: Row(
          children: [
            Flexible(
              child: Text(
                text,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: FontWeight.w600, color: color),
              ),
            ),
            const SizedBox(width: 4),
            Icon(
              filter.isActive ? Icons.filter_alt_rounded : Icons.filter_alt_outlined,
              size: 16,
              color: filter.isActive ? Colors.indigo : const Color(0xFF94A3B8),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCardDateInfo(IconData icon, String label, DateTime? value) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 16, color: Colors.grey),
        const SizedBox(width: 4),
        Text(
          '$label: ${_formatDateTime(value)}',
          style: const TextStyle(fontSize: 12, color: Colors.grey),
        ),
      ],
    );
  }

  String _formatDateTime(DateTime? date) {
    if (date == null) return '—';
    return DateFormat('dd/MM/yyyy HH:mm').format(date.toLocal());
  }

  // ----------------------------------------------------------------------
  // SELEÇÃO (desktop) E EXPORTAÇÃO PARA EXCEL
  // ----------------------------------------------------------------------

  bool _allChecked(List<InventoryModel> list) =>
      list.isNotEmpty && list.every((i) => _checkedCodes.contains(i.inventCode));

  bool _someChecked(List<InventoryModel> list) =>
      !_allChecked(list) && list.any((i) => _checkedCodes.contains(i.inventCode));

  void _toggleCheckAll(List<InventoryModel> list) {
    setState(() {
      if (_allChecked(list)) {
        _checkedCodes.removeAll(list.map((i) => i.inventCode));
      } else {
        _checkedCodes.addAll(list.map((i) => i.inventCode));
      }
    });
  }

  void _toggleCheckOne(InventoryModel item, bool? value) {
    setState(() {
      if (value == true) {
        _checkedCodes.add(item.inventCode);
      } else {
        _checkedCodes.remove(item.inventCode);
      }
    });
  }

  void _clearChecked() => setState(() => _checkedCodes.clear());

  /// Barra exibida quando há inventários marcados no grid (desktop).
  Widget _buildSelectionBar(List<InventoryModel> visible) {
    final count = _checkedCodes.length;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: _kMaxContentWidth),
        child: Container(
          margin: const EdgeInsets.fromLTRB(6, 8, 6, 0),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          decoration: BoxDecoration(
            color: Colors.indigo.withOpacity(0.08),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.indigo.withOpacity(0.2)),
          ),
          child: Row(
            children: [
              const Icon(Icons.check_circle_rounded, color: Colors.indigo, size: 18),
              const SizedBox(width: 8),
              Text(
                "$count ${count == 1 ? 'inventário selecionado' : 'inventários selecionados'}",
                style: const TextStyle(
                  color: Colors.indigo,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              TextButton.icon(
                onPressed: () => _exportToExcel(visible),
                icon: const Icon(Icons.file_download_rounded, size: 18),
                label: const Text("Exportar seleção"),
              ),
              TextButton(
                onPressed: _clearChecked,
                child: const Text("Limpar"),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Exporta para Excel as colunas do grid (exceto "Ações") dos inventários
  /// marcados que estão visíveis com os filtros atuais.
  Future<void> _exportToExcel(List<InventoryModel> visible) async {
    final toExport =
        visible.where((i) => _checkedCodes.contains(i.inventCode)).toList();

    if (toExport.isEmpty) {
      MessageService.showError("Nenhum inventário selecionado visível para exportar.");
      return;
    }

    try {
      final workbook = excel.Excel.createExcel();
      // Usa a aba padrão do arquivo. Não usar workbook.rename/delete: no
      // excel 2.x eles alteram uma lista imutável do pacote archive e
      // lançam "Unsupported operation: Cannot remove from...".
      final sheet = workbook[workbook.getDefaultSheet() ?? 'Sheet1'];

      sheet.appendRow(const [
        'Usuário',
        'Código',
        'Nome',
        'Setor',
        'Quantidade',
        'Finalizado em',
        'Baixado em',
        'Situação',
      ]);

      String fmtDate(DateTime? d) =>
          d == null ? '' : DateFormat('dd/MM/yyyy HH:mm').format(d.toLocal());

      for (final i in toExport) {
        final isFinalizado =
            i.inventStatus.toString().toLowerCase().contains('finalizado');
        sheet.appendRow([
          i.inventUser ?? '',
          i.inventCode,
          i.inventName,
          i.inventSector ?? '',
          (i.inventTotal ?? 0).toDouble(),
          fmtDate(i.inventFinished),
          fmtDate(i.inventLastDownload),
          isFinalizado ? 'Concluído' : 'Em andamento',
        ]);
      }

      final bytes = workbook.encode();
      if (bytes == null) throw Exception('Falha ao gerar o arquivo.');

      final stamp = DateFormat('yyyyMMdd_HHmm').format(DateTime.now());
      await DownloadFile.saveBytes(
        Uint8List.fromList(bytes),
        "inventarios_$stamp.xlsx",
      );

      MessageService.showSuccess(
        "Exportação concluída! (${toExport.length} ${toExport.length == 1 ? 'inventário' : 'inventários'})",
      );
    } catch (e) {
      MessageService.showError("Falha ao exportar para Excel: $e");
    }
  }

  void _selectInventoryRow(InventoryModel inventory) {
    setState(() => _selectedInventory = inventory);
  }

  Widget _buildEmptyState() {
    return const Center(child: Text("Nenhum inventário encontrado."));
  }
}